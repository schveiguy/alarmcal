module alarmcal.app;

import alarmcal.db;
import alarmcal.router;
import alarmcal.session;
import alarmcal.mail;
import alarmcal.dietutils;
import alarmcal.notifications;
import alarmcal.slack : SlackConfig;
import form = alarmcal.formudas;

import std.array;
import std.datetime;
import std.conv : text, to;
import std.string : strip;
import core.time;
import std.typecons;
import std.logger;
import std.exception;
import std.concurrency;
import std.algorithm;

import sqlbuilder.dialect.sqlite;
import sqlbuilder.dataset;

import serverino;

import iopipe.json.serialize : optional;

enum ConfigFileName = "alarmcal_config.json5";

enum GoogleMapsBaseUrl = "https://www.google.com/maps/search/?api=1&query=";

mixin ServerinoLoop;

SysTime getTime() {
    return Clock.currTime(PosixTimeZone.getTimeZone(cast()config.timeZone));
}

int cliAddUser(string[] args) {
    auto db = openDB();
    import std.conv : to;
    // args: name email password membertype
    enforce(args.length >= 4 && args.length <= 5, "usage: cli addUser name email password memberType [admin]");
    auto p = Person(
            name: args[0],
            email: args[1],
            password_hash: getPasswordHash(args[2]),
            memberType: args[3].to!MemberType,
            admin: args.length > 4 && args[4] == "admin",
            );
    db.create(p);
    import std.stdio;
    writeln(i"Added user id $(p.id) with name '$(p.name)', email '$(p.email)', member type $(p.memberType), admin = $(p.admin)");
    return 0;
}

// Verify Slack connectivity. With a target, also sends a test message:
//   user@example.com -> DM to that person (looked up by email)
//   #name            -> that channel (looked up by name)
//   anything else    -> used as a Slack channel/user ID as-is
int cliSlackTest(string[] args) {
    import alarmcal.slack;
    import std.stdio;
    enforce(args.length <= 1, "usage: cli slackTest [email|#channel|id]");
    enforce(slackEnabled, "No slack.botToken in " ~ ConfigFileName);
    auto auth = authTest();
    writeln(i"Authenticated as '$(auth.user)' in workspace '$(auth.team)'");
    if(args.length == 1) {
        string target = args[0];
        if(target.canFind('@'))
            target = lookupUserByEmail(target);
        else if(target.startsWith('#'))
            target = resolveChannel(target);
        postMessage(target, "Hello from alarmcal! Slack connectivity is working.");
        writeln(i"Posted test message to $(target)");
    }
    return 0;
}

struct Config {
    EmailConfig email;
    @optional NotificationConfig notifications;
    @optional SlackConfig slack;
    @optional string timeZone = "US/Eastern";
    @optional string host = "https://alarmcal.info";
}

shared Config config;

int main(string[] args)
{
    import std.base64 : Base64;
    import std.process : environment;
    import std.string : split;

    {
        // TODO: use actual io
        import std.file;
        import iopipe.json.serialize;
        import iopipe.json.parser;

        if(exists(ConfigFileName))
        {
            auto jt = readText(ConfigFileName).jsonTokenizer!(ParseConfig(JSON5: true));
            deserialize(jt, *cast(Config*)&config);
        }
    }

    infof("Loaded time zone: %s", cast()config.timeZone);

    // always apply migrations, but only from the main process
    if(!ServerinoProcess.isWorker)
        applyMigrations();

    // intercept the "cli" subcommand
    if (args.length > 1 && args[1] == "cli")
    {
        enforce(args.length > 2, "cli subcommand must be provided");
        switch(args[2]) {
            case "addUser":
                return cliAddUser(args[3 .. $]);
            case "slackTest":
                return cliSlackTest(args[3 .. $]);
            default:
                throw new Exception("Unknown cli command: " ~ args[2]);
        }
        return 0;
    }

    // start up the notification thread
    notificationTid = spawn(&notificationThread, );
    scope(exit) {
        notificationTid.send(Shutdown());
    }

    if (environment.get("SERVERINO_ARGS") !is null)
        args = (cast(string)Base64.decode(environment.get("SERVERINO_ARGS"))).split("\0");
    return mainServerinoLoop!OnMainThread(args);
}

void redirect(ref Output output, string location)
{
    output.addHeader("Location", location);
    output.status = 303;
}

void serveStaticFile(ref Output output, string filename, string contentType)
{
    output.addHeader("content-type", contentType);
    static import std.file;
    output.write(std.file.read(filename));
}

string getPasswordHash(string input) {
    import botan.passhash.bcrypt;
    import botan.rng.rng;
    import botan.rng.auto_rng;
    scope AutoSeededRNG rng = new AutoSeededRNG;
    return generateBcrypt(input, rng, 10);
}

T extract(T, string prefix="")(Request.SafeAccess!string data, string[] onlyThese = []) {
    T result;
    data.extract(result, onlyThese);
    return result;
}

void extract(string prefix="", T)(Request.SafeAccess!string data, ref T target, string[] onlyThese = []) {
    import std.traits;
    import std.conv;
    import sqlbuilder.uda;
    import std.stdio;
    import std.string : strip;

    static foreach(idx; 0 .. T.tupleof.length) {
        static if(!hasUDA!(target.tupleof[idx], autoIncrement) && !hasUDA!(target.tupleof[idx], form.noform)){
            if(onlyThese.length == 0 || onlyThese.canFind(__traits(identifier, T.tupleof[idx]))) {
                alias FT = typeof(target.tupleof[idx]);
                enum formname = prefix ~ __traits(identifier, T.tupleof[idx]);
                static if(hasUDA!(target.tupleof[idx], form.password)) {
                    auto pw = data.read(formname).to!string;
                    if (pw.strip.length > 0) {
                        // password was provided, hash it.
                        auto hash = getPasswordHash(pw);
                        target.tupleof[idx] = hash.to!FT;
                    }
                    // else, leave the existing field.
                }
                else static if(is(FT == DateTime)) {
                    static if(hasUDA!(target.tupleof[idx], form.timeOnly)) {
                        target.tupleof[idx] = DateTime(Date.init, parseTime(data.read(formname)));
                    } else {
                        target.tupleof[idx] = DateTime(Date.fromISOExtString(data.read(formname ~ "_d")),
                                parseTime(data.read(formname ~ "_t")));
                    }
                }
                else static if(is(FT == Date)) {
                    target.tupleof[idx] = Date.fromISOExtString(data.read(formname));
                }
                else static if(is(FT == bool)) {
                    // booleans are a checkbox, and only if they are checked is the value transmitted.
                    target.tupleof[idx] = data.read(formname, "false").to!bool;
                }
                else {
                    auto val = data.read(formname);
                    if(val.length == 0)
                    {
                        static if (!(hasUDA!(target.tupleof[idx], form.optional)))
                            throw new Exception("Need required field " ~ formname);
                    }
                    else
                        target.tupleof[idx] = val.to!FT;
                }
            }
        }
    }
}

// Like extract, but for bulk edits: a blank value (or "null" for enum-like fields, or for the
// tri-state booleans) means "leave this field alone". Applies to a single item; the caller
// decides which items to process.
void extractBulk(string prefix="", T)(Request.SafeAccess!string data, ref T target, string[] onlyThese = []) {
    import std.traits;
    import std.conv;
    import sqlbuilder.uda;
    import std.string : strip;

    static foreach(idx; 0 .. T.tupleof.length) {
        static if(!hasUDA!(target.tupleof[idx], autoIncrement) && !hasUDA!(target.tupleof[idx], form.noform) &&
                !hasUDA!(target.tupleof[idx], form.password)) {
            if(onlyThese.length == 0 || onlyThese.canFind(__traits(identifier, T.tupleof[idx]))) {
                alias FT = typeof(target.tupleof[idx]);
                enum formname = prefix ~ __traits(identifier, T.tupleof[idx]);
                static if(is(FT == DateTime)) {
                    static if(hasUDA!(target.tupleof[idx], form.timeOnly)) {
                        auto t = data.read(formname);
                        if(t.length > 0)
                            target.tupleof[idx] = DateTime(target.tupleof[idx].date, parseTime(t));
                    } else {
                        // date and time may be independently "various"
                        auto d = data.read(formname ~ "_d");
                        auto t = data.read(formname ~ "_t");
                        auto date = target.tupleof[idx].date;
                        auto tod = target.tupleof[idx].timeOfDay;
                        if(d.length > 0)
                            date = Date.fromISOExtString(d);
                        if(t.length > 0)
                            tod = parseTime(t);
                        target.tupleof[idx] = DateTime(date, tod);
                    }
                }
                else static if(is(FT == Date)) {
                    auto d = data.read(formname);
                    if(d.length > 0)
                        target.tupleof[idx] = Date.fromISOExtString(d);
                }
                else static if(is(FT == bool)) {
                    // "true"/"false" to set, anything else ("null" or absent) to leave alone
                    auto b = data.read(formname, "null");
                    if(b == "true" || b == "false")
                        target.tupleof[idx] = b.to!bool;
                }
                else {
                    string val = data.read(formname);
                    static if(is(FT == enum) || hasUDA!(target.tupleof[idx], form.dbenum)) {
                        if(val == "null")
                            val = "";
                    }
                    if(val.length > 0)
                        target.tupleof[idx] = val.to!FT;
                }
            }
        }
    }
}

// The ids of the items selected for a bulk edit.
int[] bulkIds(Request request) {
    import std.conv : to;
    return request.post.readAll("id").map!(to!int).array;
}

Event extractEvent(string prefix="")(Request.SafeAccess!string data) {
    auto event = extract!(Event, prefix)(data);
    // fix end event date to match start date
    event.end.date = event.start.date;
    return event;
}


struct EventInfo
{
    Event event;
    PersonEvent[] attendees; // people who RSVP'd as attending
    PersonEvent[] declined; // people who RSVP'd as not attending
    bool isSignedUp(int id) {
        import std.algorithm : canFind;
        return attendees.canFind!((ref PersonEvent pe, int id) => pe.person_id == id)(id);
    }
    bool hasDeclined(int id) {
        import std.algorithm : canFind;
        return declined.canFind!((ref PersonEvent pe, int id) => pe.person_id == id)(id);
    }
}

struct CalendarDay
{
    Date date;
    EventInfo[] events; // sorted by start time
}

private void generateInvite(ref Person p) {
    import botan.rng.auto_rng;
    import std.digest : toHexString, LetterCase;

    scope AutoSeededRNG rng = new AutoSeededRNG;
    ubyte[32] buf;
    rng.randomize(buf.ptr, buf.length);
    p.invitation_id = toHexString!(LetterCase.lower)(buf).idup;

    // disable any password reset information
    p.reset_password_id.nullify;
    p.reset_password_time.nullify;
}

@requestScope
{
    Person currentUser;
    Session currentSession;
    AutoClosingDatabase db;
}

Nullable!CalendarDay[][] getMonth(Date date, Event[][Date] events)
{
    Nullable!CalendarDay[][] cal;
    date.day = 1;
    auto curmon = date.month;
    if(date.dayOfWeek != DayOfWeek.sun) {
        cal.length += 1;
        foreach(d; DayOfWeek.sun .. date.dayOfWeek)
            cal[$-1] ~= Nullable!CalendarDay();
    }
    while(curmon == date.month) {
        if(date.dayOfWeek == DayOfWeek.sun) {
            // start a new week.
            cal.length += 1;
        }
        auto cd = CalendarDay(date);
        if(auto evs = date in events) {
            foreach(ev; *evs) {
                auto evi = EventInfo(ev);
                DataSet!PersonEvent ds;
                foreach(rsvp; db.fetch(select(ds).where(i"$(ds.event_id) = $(ev.id)"))) {
                    (rsvp.attending ? evi.attendees : evi.declined) ~= rsvp;
                }
                cd.events ~= evi;
            }
        }
        cal[$-1] ~= nullable(cd);
        date += 1.days;
    }
    foreach(d; cal[$-1][$-1].get.date.dayOfWeek + 1 .. DayOfWeek.sat + 1)
        cal[$-1].length += 1;

    return cal;
}

Person[int] getPersonMap() {
    DataSet!Person ds;
    Person[int] result;
    foreach(p; db.fetch(select(ds))) result[p.id] = p;
    return result;
}

/// Value of a db enum field meaning "create/update an ad hoc value from an input field"
enum adhocChoice = -2;

bool isHttpUrl(string address) {
    import std.algorithm : startsWith;
    import std.string : strip, toLower;
    auto a = address.strip.toLower;
    return a.startsWith("http://") || a.startsWith("https://");
}

/// A link to the location: the address itself if it is a URL, otherwise a maps search.
string locationLink(string address) {
    import std.uri : encodeComponent;
    import std.string : strip;
    address = address.strip;
    if(!address.length) return "";
    return isHttpUrl(address) ? address : GoogleMapsBaseUrl ~ encodeComponent(address);
}

string locationDisplayName(Location l) {
    if(l.name.length) return l.name;
    return isHttpUrl(l.address) ? "Online meeting" : l.address;
}

int createAdhocLocation(string address) {
    Location l;
    l.address = address;
    l.adhoc = true;
    db.create(l);
    infof("Created ad hoc location id:%s at '%s'", l.id, l.address);
    return l.id;
}

/// Remove an ad hoc location once no event refers to it anymore.
void deleteLocationIfUnused(int id) {
    DataSet!Location ds;
    auto loc = db.fetchOne(select(ds, count(ds.events.id)).where(i"$(ds.id) == $(id)").groupBy(ds.id));
    if(!loc[0].adhoc) return;
    if(loc[1] == 0) {
        db.erase(loc[0]);
        infof("Deleted unused ad hoc location id:%s", id);
    }
}

Location[int] getLocationMap() {
    DataSet!Location ds;
    Location[int] result;
    foreach(l; db.fetch(select(ds))) result[l.id] = l;
    return result;
}

bool isHttpsRequest(Request request)
{
    return request.header.read("x-forwarded-proto", "") == "https";
}

// Upper bound on how long the browser is allowed to retain the cookie. This is
// intentionally much longer than `sessionDuration`: the actual sliding 7-day
// inactivity timeout is enforced server-side by `validateSession`, which
// extends `Session.expires` in the database on every valid request. Because
// serverino treats any `output.setCookie` call as "this endpoint produced the
// response" (it marks Output dirty, which stops any further routing for the
// request - see worker.d's callUntilIsDirty), `checkSession` below must NOT
// reissue the cookie on every request, or it would swallow every authenticated
// page load before the real route handler ever runs. Setting a long, fixed
// client-side Max-Age once at login sidesteps that entirely: the cookie is
// just a storage cap, not the security boundary.
enum cookieMaxAge = 400.days;

void setSessionCookie(Request request, Output output, string token)
{
    output.setCookie(Cookie("session", token)
            .path("/")
            .httpOnly()
            .sameSite(Cookie.SameSite.Lax)
            .maxAge(cookieMaxAge)
            .secure(isHttpsRequest(request)));
}

@priority(10)
@endpoint
void checkSession(Request request, Output output){
    db = openDB();
    auto token = request.cookie.read("session", "");
    currentSession = validateSession(db, token);
    if(currentSession.id != -1)
    {
        currentUser = db.fetchUsingKey!Person(currentSession.person_id);
        return;
    }

    import std.algorithm : startsWith, splitter;
    static immutable nonAuthPaths = [
        "/login",
        "/invite",
        "/performLogin",
        "/poke",
        "/slack/events", // authenticated by Slack's request signature instead
        "/forgotpassword",
        "/performForgotPassword",
        "/calendarData",
    ];
    if(nonAuthPaths.canFind(request.path) || request.path.startsWith("/assets/"))
        return;

    auto url = "/login";
    if(request.method == Request.Method.Get) {
        import std.uri;
        url = "/login?url=" ~ encodeComponent(request.rawUri);
    }
    output.redirect(url);
}

@endpoint
@getRoute!"/login"
void loginForm(Request request, Output output) {
    string redirectUrl = request.get.read("url", "/");
    if(currentUser.id != -1)
        return output.redirect(redirectUrl);
    bool error = false;
    output.renderDiet!("login.dt", error, redirectUrl);
}

@endpoint
@postRoute!"/performLogin"
void performLogin(Request request, Output output) {
    auto redirectUrl = request.post.read("url", "/");
    if(currentUser.id != -1)
        // log out the current user, they are not going to be logged in any more.
        endSession(db, request.cookie.read("session", ""));

    auto email = request.post.read("email", "");
    auto password = request.post.read("password", "");
    DataSet!Person ds;
    // disable logins if your user is just invited. They must use the invite link.
    auto candidate = db.fetchOne(select(ds).where(i"$(ds.email) = $(email) AND $(ds.invitation_id) IS NULL AND $(ds.active) = 1"), Person.init);
    import botan.passhash.bcrypt;
    if(candidate.id == -1 || candidate.password_hash == "" || !checkBcrypt(password, candidate.password_hash)) {
        warningf("Failed login attempt for email %s", email);
        output.status = 401;
        bool error = true;
        return output.renderDiet!("login.dt", error, redirectUrl);
    }

    auto session = startSession(db, candidate.id);
    setSessionCookie(request, output, session.token);
    infof("User %s logged in", candidate.email);
    output.redirect(redirectUrl);
}

@endpoint
@route!"/invite"
void handleInvitation(Request request, Output output) {
    if(currentUser.id != -1)
    {
        // already logged in, log the user out
        endSession(db, request.cookie.read("session", ""));
        currentUser = Person.init;
        currentSession = Session.init;
    }
    auto id = request.get.read("id", "");
    DataSet!Person ds;
    auto newUser = db.fetchOne(select(ds).where(i"$(ds.invitation_id) = $(id)"), Person.init);
    if(newUser.id == -1) {
        output.status = 400;
        return output.renderDiet!("invalidInvite.dt");
    }
    if(request.method == Request.Method.Get) {
        return output.renderDiet!("processInvitation.dt", newUser);
    }
    else if(request.method == Request.Method.Post) {
        // clear the password
        newUser.password_hash = "";
        request.post.extract(newUser, onlyThese: ["name", "password_hash"]);
        if(newUser.password_hash == "") {
            output.status = 400;
            return output.messageRedirect("Password required", "Password required for creating your account");
        }
        // new password should be set, clear the invitation
        newUser.invitation_id.nullify();
        db.save(newUser);
        infof("Person with email %s used their invitation with id %s to register their account", newUser.email, id);
        infof("Person id:%d '%s' set their password via account registration", newUser.id, newUser.name);
        return output.renderDiet!("invitationUsed.dt", newUser);
    }
}

enum passwordResetValidDuration = 20.minutes;

@endpoint
@postRoute!"/performForgotPassword"
void performForgotPassword(Request request, Output output) {
    if(currentUser.id != -1)
        return output.redirect("/");

    auto email = request.post.read("email", "");
    DataSet!Person ds;
    auto candidate = db.fetchOne(select(ds).where(i"$(ds.email) = $(email)"), Person.init);
    if(candidate.id != -1 && candidate.active) {
        candidate.reset_password_id = generateSessionToken();
        candidate.reset_password_time = cast(DateTime)getTime();
        db.save(candidate);
        infof("Password reset requested for person id:%d '%s' (%s), reset code generated", candidate.id, candidate.name, candidate.email);
        sendPasswordResetEmail(candidate);
    }
    else {
        if(candidate.id == -1)
            infof("Password reset requested for unknown email %s", email);
        else
            infof("Password reset requested for inactive user %s with email %s", candidate.id, email);
    }
    output.renderDiet!("passwordResetSent.dt");
}

@endpoint
@route!"/forgotpassword"
void handleForgotPassword(Request request, Output output) {
    if(currentUser.id != -1)
    {
        // already logged in, log the user out
        endSession(db, request.cookie.read("session", ""));
        currentUser = Person.init;
        currentSession = Session.init;
    }
    auto id = request.get.read("id", "");
    DataSet!Person ds;
    auto candidate = db.fetchOne(select(ds).where(i"$(ds.reset_password_id) = $(id)"), Person.init);
    auto now = cast(DateTime)getTime();
    bool valid = candidate.id != -1 && !candidate.reset_password_time.isNull &&
        (now - candidate.reset_password_time.get) <= passwordResetValidDuration;
    if(!valid) {
        output.status = 400;
        return output.renderDiet!("invalidPasswordReset.dt");
    }
    static struct Parameters {
        @(form.password) string password;
    }
    if(request.method == Request.Method.Get) {
        return output.renderDiet!("resetPassword.dt", candidate, Parameters);
    }
    else if(request.method == Request.Method.Post) {
        // clear the password
        candidate.password_hash = "";
        auto p = request.post.extract!Parameters;
        if(p.password == "") {
            output.status = 400;
            return output.messageRedirect("Password required", "Password field required. Use the back button to try again.");
        }
        // new password has been set, clear the reset code
        candidate.reset_password_id.nullify();
        candidate.reset_password_time.nullify();
        candidate.invitation_id.nullify();
        candidate.password_hash = p.password;
        db.save(candidate);
        endAllSessions(db, candidate.id);
        infof("Person id:%d '%s' changed their password via forgot-password link, all sessions invalidated", candidate.id, candidate.name);
        return output.renderDiet!("passwordResetComplete.dt", candidate);
    }
}


@endpoint
@getRoute!"/logout"
void logout(Request request, Output output) {
    if(currentUser.id != -1)
        endSession(db, request.cookie.read("session", ""));
    output.setCookie(Cookie("session", "").invalidate());
    output.redirect("/login");
}

// Mentors can record volunteer hours for any event that has started.
bool canEditVolunteerHours(ref const Event ev) {
    return currentUser.memberType == MemberType.mentor && ev.start.date <= cast(Date)getTime();
}

// Whether to offer Take Attendance for an event on the calendar. Mirrors
// takeAttendanceDenied, using the already-loaded attendee list.
bool canTakeAttendance(ref EventInfo ev) {
    import std.algorithm : canFind;
    return currentUser.memberType == MemberType.mentor
        && ev.event.start.date <= cast(Date)getTime()
        && ev.attendees.canFind!((ref PersonEvent pe) => pe.person_id == currentUser.id && pe.attendanceRecorded);
}

struct IndexViewModel {
    enum DisplayStyle {
        calendar,
        list,
    }
    struct Params {
        @(form.optional) bool my_events;
        @(form.optional) DisplayStyle style;
    }
    Params params;
    Person[int] people;
    Location[int] locations;
    Nullable!CalendarDay[][][] cal;

    struct EventAnalysis {
        bool imGoing;
        bool iDeclined;

        int studentCount;
        int mentorCount;
        int parentCount;
        int adultCount;
        int attendeeCount;

        bool studentsSatisfied;
        bool studentsMaxxed;
        bool adultsSatisfied;
        bool mentorsSatisfied;

        string locName;
        string locAddr;
        string locMapsUrl;
    }

    EventAnalysis eventAnalysis(ref EventInfo ev) {
        auto loc = locations.get(ev.event.location_id, Location.init);
        auto memberTypes = ev.attendees.map!(att => people[att.person_id].memberType);
        auto retval = EventAnalysis(
                imGoing: ev.isSignedUp(currentUser.id),
                iDeclined: ev.hasDeclined(currentUser.id),
                studentCount: cast(int)memberTypes.count(MemberType.student),
                mentorCount: cast(int)memberTypes.count(MemberType.mentor),
                parentCount: cast(int)memberTypes.count(MemberType.parent),
                locName: locationDisplayName(loc),
                locAddr: loc.address,
                locMapsUrl: locationLink(loc.address)
        );
        retval.adultCount = retval.mentorCount + retval.parentCount;
        retval.attendeeCount = retval.adultCount + retval.studentCount;
        retval.mentorsSatisfied = ev.event.minAdults == 0 || retval.mentorCount >= 1;
        retval.studentsSatisfied = retval.studentCount >= ev.event.minStudents;
        retval.studentsMaxxed = currentUser.memberType == MemberType.student && ev.event.maxStudents > 0 && retval.studentCount >= ev.event.maxStudents;
        retval.adultsSatisfied = retval.adultCount >= ev.event.minAdults;
        return retval;
    }

    string eventJsonData(ref EventInfo ev) {
        import iopipe.json;
        import std.format : formattedWrite;

        // serialize the event by customizing output designed to work with the web page.
        static struct SerializerPolicy {
            Person[int] people;

            void serializeImpl(T, Writer)(ref Writer writer, ref T item) {
                static if(is(T == DateTime)) {
                    writer.beginString();
                    formattedWrite((const char[] data) { writer.addStringData(data); },
                            "%s %s", item.date.fullDatePrinter, item.timeOfDay.timePrinter);
                    writer.endString();
                }
                else static if(is(T == TimeOfDay)) {
                    writer.beginString();
                    formattedWrite((const char[] data) { writer.addStringData(data); },
                            "%s", item.timePrinter);
                    writer.endString();
                }
                else static if(is(T == PersonEvent)) {
                    // write as a json object with name, type, checkedIn
                    static struct PersonView {
                        string name;
                        MemberType type;
                        bool checkedIn;
                        string message;
                    }
                    auto p = people[item.person_id];
                    auto pv = PersonView(
                        name: p.name,
                        type: p.memberType,
                        checkedIn: item.attendanceRecorded,
                        message: item.message
                    );

                    serializeImpl(writer, pv);
                }
                else iopipe.json.serialize.serializeImpl(this, writer, item);
            }
        }

        static struct EventInfoView {
            int id;
            string title;
            DateTime start;
            TimeOfDay end;
            EventType type;
            int minStudents;
            int maxStudents;
            int minAdults;
            bool prospectsAllowed;
            bool canEditVolunteer; // current user is a mentor and the event has started
            bool canTakeAttendance; // current user is a mentor checked in to this event

            EventAnalysis analysis;

            PersonEvent[] attendees;
            PersonEvent[] declined;
        }

        auto eiv = EventInfoView(
                id: ev.event.id,
                title: ev.event.title,
                start: ev.event.start,
                end: ev.event.end.timeOfDay,
                type: ev.event.type,
                minStudents: ev.event.minStudents,
                maxStudents: ev.event.maxStudents,
                minAdults: ev.event.minAdults,
                prospectsAllowed: ev.event.prospectsAllowed,
                canEditVolunteer: canEditVolunteerHours(ev.event),
                canTakeAttendance: canTakeAttendance(ev),

                analysis: eventAnalysis(ev),

                attendees: currentUser.prospect ? [] : ev.attendees,
                declined: currentUser.prospect ? [] : ev.declined,
        );

        return eiv.serialize(SerializerPolicy(people));
    }
}

void messageRedirect(Output output, string result, string message)
{
    output.renderDiet!("messageRedirect.dt", result, message);
}

IndexViewModel buildIndexViewModel(Request request)
{
    IndexViewModel model;
    request.get.extract(model.params);

    // figure out the days we need to pay attention to, up to one month before the current month
    Date minDate = cast(Date)getTime();
    minDate.day = 1;
    minDate.add!"months"(-1);
    DataSet!Event ds;
    Event[][Date] events;
    Date maxDate = minDate;
    auto query = select(ds).where(ds.start, " >= ", DateTime(minDate, TimeOfDay(0, 0, 0)).param);
    // filter events for prospects
    if(currentUser.prospect)
        query = query.where(i"$(ds.prospectsAllowed) = 1");
    if (model.params.my_events) {
        query = query.where(i"$(ds.people.person_id) = $(currentUser.id) AND $(ds.people.attending) = 1");
    }
    foreach(ev; db.fetch(query))
    {
        if(ev.start.date > maxDate) maxDate = ev.start.date;
        events.require(ev.start.date) ~= ev;
    }
    while(minDate <= maxDate)
    {
        model.cal ~= getMonth(minDate, events);
        minDate.add!"months"(1);
    }
    model.people = getPersonMap();
    model.locations = getLocationMap();
    return model;
}

@endpoint
@getRoute!"/"
void index(Request request, Output output)
{
    auto model = buildIndexViewModel(request);
    output.renderDiet!("index.dt", model, currentUser);
}

@endpoint
@getRoute!"/calendarData"
void calendarData(Request request, Output output)
{
    // if not logged in, then return an error instead, we don't want to redirect to login.
    if(currentSession.id == -1) {
        output.status = 401;
        return;
    }
    auto model = buildIndexViewModel(request);
    output.renderDiet!("calendarFragment.dt", model, currentUser);
}

@endpoint
@getRoute!"/addEvent"
void addEventForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can add a new event");
    }
    output.renderDiet!("addEvent.dt", currentUser);
}

@endpoint
@postRoute!"/performAddEvent"
void performAddEvent(Request request, Output output) {
    import std.conv : to;
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can add a new event");
    }
    auto e = request.post.extractEvent();
    if (e.start > e.end) {
        output.status = 400;
        return output.messageRedirect("Error", "End time cannot be prior to start time");
    }
    static struct Repeat {
        bool sun, mon, tue, wed, thu, fri, sat;
        Date end;
        bool[7] days() => [sun, mon, tue, wed, thu, fri, sat];
    }
    bool doRepeat = request.post.read("repeat", "false").to!bool;
    Repeat repeat;

    if (doRepeat) {
        request.post.extract!"repeat_"(repeat);
        if(repeat.days[].canFind(true)) {
            auto maxEndDate = e.start.date;
            maxEndDate.add!"years"(1);
            if (repeat.end > maxEndDate) {
                output.status = 400;
                return output.messageRedirect("Error", "Repeat end date must be within 1 year of the event start date");
            }
        }
        else
            // no repeat days were selected, ignore.
            doRepeat = false;
    }

    if (e.location_id == adhocChoice) {
        import std.string : strip;
        auto address = request.post.read("location_id_adhocVal", "").strip;
        if (address.length == 0) {
            output.status = 400;
            return output.messageRedirect("Error", "Please enter an address or URL for the ad hoc location");
        }
        e.location_id = createAdhocLocation(address);
    }

    // have everything we need, actually modify the database
    db.create(e);
    infof("Created event %s (id:%s) of type %s at location id %s, starting at %s ending at %s (min students %s, max students %s, min adults %s)",
            e.title, e.id, e.type, e.location_id, e.start, e.end, e.minStudents, e.maxStudents, e.minAdults);

    if (doRepeat) {
        // update the original event with the repeat tag id
        e.tag_id = nullable(e.id);
        db.save(e);

        auto duration = e.end - e.start;
        auto curDate = e.start.date + 1.days;
        auto repeatDays = repeat.days;
        while (curDate <= repeat.end) {
            if (repeatDays[curDate.dayOfWeek]) {
                Event repeated = e;
                repeated.id = 0;
                repeated.start = DateTime(curDate, e.start.timeOfDay);
                repeated.end = repeated.start + duration;
                db.create(repeated);
                infof("Created repeated event (id=%s) on %s", repeated.id, repeated.start);
            }
            curDate += 1.days;
        }
    }

    output.redirect("/");
}


@endpoint
@getRoute!"/addPerson"
void addPersonForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can add a person");
    }
    output.renderDiet!("addPerson.dt", currentUser);
}

@endpoint
@postRoute!"/performAddPerson"
void performAddPerson(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can add a person");
    }
    auto isInvite = request.post.read("sendInvite", "false") == "true";
    auto p = request.post.extract!Person();
    if(!isInvite && p.password_hash == null)
    {
        output.status = 400;
        return output.messageRedirect("Password required", "Password required for adding a person");
    }
    if(isInvite) {
        p.generateInvite();
    }
    db.create(p);
    infof("Created person id:%s '%s' type=%s email=%s admin=%s active=%s by %s", p.id, p.name, p.memberType, p.email, p.admin, p.active, currentUser.name);
    if(isInvite) {
        infof("Email invitation sent to %s", p.email);
        sendInviteEmail(p);
    }
    output.redirect("/");
}

@endpoint
@getRoute!"/addLocation"
void addLocationForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can add a location");
    }
    output.renderDiet!("addLocation.dt", currentUser);
}

@endpoint
@postRoute!"/performAddLocation"
void performAddLocation(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can add a location");
    }
    auto l = request.post.extract!Location();
    db.create(l);
    infof("Created location %s at address %s", l.name, l.address);
    output.redirect("/");
}

@endpoint
@getRoute!"/persons"
void listPersonsRoute(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can view the person list");
    }
    import std.array;
    DataSet!Person ds;
    auto persons = db.fetch(select(ds)).array;
    output.renderDiet!("listPersons.dt", currentUser, persons);
}

@endpoint
@getRoute!"/editPerson"
void editPersonForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit a person");
    }
    static struct params { int id; }
    auto p = request.get.extract!params;
    auto item = db.fetchUsingKey!Person(p.id);
    output.renderDiet!("editPerson.dt", currentUser, item);
}

@endpoint
@postRoute!"/performEditPerson"
void performEditPerson(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit a person");
    }
    import std.conv : to;
    auto p = db.fetchUsingKey!Person(request.post.read("id").to!int);
    auto origPW = p.password_hash;
    request.post.extract(p);

    auto resend_invitation = request.post.read("resend_invite", "false").to!bool;
    if (resend_invitation && !p.invitation_id.isNull) {
        // regenerate an invitation
        p.generateInvite();
    }
    auto pwChanged = origPW != p.password_hash;
    db.save(p);
    if(pwChanged) {
        endAllSessions(db, p.id);
        infof("Password changed for person id:%s '%s' by %s, all sessions invalidated", p.id, p.name, currentUser.name);
    }
    infof("Updated person id:%s '%s' type=%s email=%s admin=%s prospect=%s active=%s by %s", p.id, p.name, p.memberType, p.email, p.admin, p.prospect, p.active, currentUser.name);

    if(resend_invitation) {
        infof("Email invitation sent to %s", p.email);
        sendInviteEmail(p);
    }
    output.redirect("/persons");
}

@endpoint
@postRoute!"/bulkEditPerson"
void bulkEditPersonForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit people");
    }
    auto ids = request.bulkIds;
    if(ids.length == 0) {
        output.status = 400;
        return output.messageRedirect("Nothing selected", "Select at least one item to edit");
    }
    Person[] items = ids.map!(id => db.fetchUsingKey!Person(id)).array;
    output.renderDiet!("bulkEditPerson.dt", currentUser, items);
}

@endpoint
@postRoute!"/performBulkEditPerson"
void performBulkEditPerson(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit people");
    }
    auto ids = request.bulkIds;
    if(ids.length == 0) {
        output.status = 400;
        return output.messageRedirect("Nothing selected", "Select at least one item to edit");
    }
    db.begin();
    scope(failure) db.rollback();
    foreach(id; ids) {
        auto p = db.fetchUsingKey!Person(id);
        auto origPW = p.password_hash;
        request.post.extractBulk(p);
        db.save(p);
        infof("Bulk updated person id:%s '%s' type=%s email=%s admin=%s prospect=%s active=%s by %s", p.id, p.name, p.memberType, p.email, p.admin, p.prospect, p.active, currentUser.name);
    }
    db.commit();
    output.redirect("/persons");
}

@endpoint
@getRoute!"/editProfile"
void editProfileForm(Request request, Output output) {
    output.renderDiet!("editProfile.dt", currentUser);
}

@endpoint
@postRoute!"/performEditProfile"
void performEditProfile(Request request, Output output) {
    import std.conv : to;
    auto p = currentUser;
    request.post.extract(p, onlyThese: ["name", "email", "password_hash", "slackNotifications"]);
    auto pwChanged = currentUser.password_hash != p.password_hash;
    db.save(p);
    if(pwChanged) {
        endAllSessions(db, p.id);
        infof("Person id:%d '%s' changed their password, all other sessions invalidated", p.id, p.name);
    }
    infof("Person id:%s '%s' changed their profile, email=%s", p.id, p.name, p.email);
    output.redirect("/");
}

@endpoint
@getRoute!"/locations"
void listLocationsRoute(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can view the location list");
    }
    import std.array;
    DataSet!Location ds;
    auto locations = db.fetch(select(ds).where(ds.adhoc, " = ", false.param)).array;
    output.renderDiet!("listLocations.dt", currentUser, locations);
}

@endpoint
@getRoute!"/editLocation"
void editLocationForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit a location");
    }
    static struct params { int id; }
    auto p = request.get.extract!params;
    auto item = db.fetchUsingKey!Location(p.id);
    output.renderDiet!("editLocation.dt", currentUser, item);
}

@endpoint
@postRoute!"/performEditLocation"
void performEditLocation(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit a location");
    }
    import std.conv : to;
    auto l = request.post.extract!Location();
    l.id = request.post.read("id").to!int;
    db.save(l);
    infof("Updated location id:%s '%s' at '%s' by %s", l.id, l.name, l.address, currentUser.name);
    output.redirect("/locations");
}

@endpoint
@postRoute!"/bulkEditLocation"
void bulkEditLocationForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit locations");
    }
    auto ids = request.bulkIds;
    if(ids.length == 0) {
        output.status = 400;
        return output.messageRedirect("Nothing selected", "Select at least one item to edit");
    }
    Location[] items = ids.map!(id => db.fetchUsingKey!Location(id)).array;
    output.renderDiet!("bulkEditLocation.dt", currentUser, items);
}

@endpoint
@postRoute!"/performBulkEditLocation"
void performBulkEditLocation(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit locations");
    }
    auto ids = request.bulkIds;
    if(ids.length == 0) {
        output.status = 400;
        return output.messageRedirect("Nothing selected", "Select at least one item to edit");
    }
    db.begin();
    scope(failure) db.rollback();
    foreach(id; ids) {
        auto l = db.fetchUsingKey!Location(id);
        request.post.extractBulk(l);
        db.save(l);
        infof("Bulk updated location id:%s '%s' at '%s' by %s", l.id, l.name, l.address, currentUser.name);
    }
    db.commit();
    output.redirect("/locations");
}

@endpoint
@getRoute!"/editEvent"
void editEventForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit an event");
    }
    static struct params { int id; }
    auto p = request.get.extract!params;
    auto item = db.fetchUsingKey!Event(p.id);
    bool isSeries = !item.tag_id.isNull;
    output.renderDiet!("editEvent.dt", currentUser, item, isSeries);
}

@endpoint
@postRoute!"/performEditEvent"
void performEditEvent(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can edit an event");
    }
    import std.conv : to;
    auto e = request.post.extractEvent();
    if (e.start > e.end) {
        output.status = 400;
        return output.messageRedirect("Error", "End time cannot be prior to start time");
    }
    e.id = request.post.read("id").to!int;
    auto existing = db.fetchUsingKey!Event(Event.init, e.id);
    if(existing.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid event", i"Invalid event id specified: $(e.id)".text);
    }

    if (e.location_id == adhocChoice) {
        import std.string : strip;
        auto address = request.post.read("location_id_adhocVal", "").strip;
        if (address.length == 0) {
            output.status = 400;
            return output.messageRedirect("Error", "Please enter an address or URL for the ad hoc location");
        }
        // edit the existing ad hoc location in place only if no other event (e.g. in the same series) uses it
        auto oldLoc = db.fetchUsingKey(Location.init, existing.location_id);
        bool reuse = false;
        if (oldLoc.adhoc) {
            DataSet!Event lds;
            long eventsAtLocation = db.fetchOne(select(count(lds.id))
                .where(i"$(lds.location_id) = $(oldLoc.id)"));
            reuse = eventsAtLocation == 1;
        }
        if (reuse) {
            if (oldLoc.address != address) {
                infof("Updated ad hoc location id:%s from '%s' to '%s' by %s", oldLoc.id, oldLoc.address, address, currentUser.name);
                oldLoc.address = address;
                db.save(oldLoc);
            }
            e.location_id = oldLoc.id;
        } else {
            e.location_id = createAdhocLocation(address);
        }
    }

    if (!existing.tag_id.isNull && request.post.read("apply_to", "this") == "subsequent") {
        int rootId = existing.tag_id.get;
        auto duration = e.end - e.start;
        DataSet!Event ds;
        auto subsequent = db.fetch(select(ds)
            .where(ds.tag_id, " = ", rootId.param, " AND ", ds.start, " > ", existing.start.param)).array;
        if (subsequent.length > 0) {
            // break off from the original tag id (if not this event)
            e.tag_id = nullable(e.id);
            foreach (ref ev; subsequent) {
                ev.tag_id = e.tag_id;
                ev.title = e.title;
                ev.type = e.type;
                ev.location_id = e.location_id;
                ev.maxStudents = e.maxStudents;
                ev.minStudents = e.minStudents;
                ev.minAdults = e.minAdults;
                ev.prospectsAllowed = e.prospectsAllowed;
                ev.start = DateTime(ev.start.date, e.start.timeOfDay);
                ev.end = ev.start + duration;
                db.save(ev);
                sendEventEmail(ev, "Event has been modified.", isAttending: true);
                infof("Updated subsequent event '%s' (id:%s) starting %s, by %s", ev.title, ev.id, ev.start, currentUser.name);
            }
        }
    }
    // save the actual event.
    db.save(e);
    sendEventEmail(e, "Event has been modified.", isAttending: true);
    infof("Updated event '%s' (id:%s) starting %s, by %s", e.title, e.id, e.start, currentUser.name);
    if (existing.location_id != e.location_id)
        deleteLocationIfUnused(existing.location_id);

    output.redirect("/");
}

@endpoint
@getRoute!"/deleteEvent"
void deleteEventForm(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can delete an event");
    }
    static struct params { int id; }
    auto p = request.get.extract!params;
    auto item = db.fetchUsingKey!Event(p.id);
    auto locationName = locationDisplayName(db.fetchUsingKey!Location(item.location_id));
    DataSet!PersonEvent pesds;
    auto rsvps = db.fetch(select(pesds).where(pesds.event_id, " = ", item.id.param)).array;
    auto personMap = getPersonMap();
    bool isSeries = !item.tag_id.isNull;
    long subsequentCount = 0;
    if (isSeries) {
        DataSet!Event evds;
        subsequentCount = db.fetchOne(select(count(evds.id))
            .where(evds.tag_id, " = ", item.tag_id.get.param, " AND ", evds.start, " > ", item.start.param));
    }
    output.renderDiet!("deleteEvent.dt", currentUser, item, locationName, rsvps, personMap, isSeries, subsequentCount);
}

@endpoint
@postRoute!"/performDeleteEvent"
void performDeleteEvent(Request request, Output output) {
    if(!currentUser.admin) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only administrators can delete an event");
    }
    import std.conv : to;
    int id = request.post.read("id").to!int;
    auto existing = db.fetchUsingKey!Event(Event.init, id);
    if(existing.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid event", i"Invalid event id specified: $(id)".text);
    }

    DataSet!PersonEvent pes;

    void eraseEvent(Event ev) {
        // send out any notifications of the event being deleted
        sendEventEmail(ev, "The event has been removed from the calendar", isAttending: false);
        db.perform(removeFrom(pes.tableDef).where(pes.event_id, " = ", ev.id.param));
        db.erase(ev);
        deleteLocationIfUnused(ev.location_id);
        infof("Deleted event '%s' (id:%s) starting %s, by %s", ev.title, ev.id, ev.start, currentUser.name);
    }

    if (request.post.read("delete_scope", "this") == "subsequent" && !existing.tag_id.isNull) {
        int rootId = existing.tag_id.get;
        DataSet!Event evds;
        auto toDelete = db.fetch(select(evds)
            .where(evds.tag_id, " = ", rootId.param, " AND ", evds.start, " >= ", existing.start.param)).array;
        foreach (ev; toDelete)
            eraseEvent(ev);
    } else {
        eraseEvent(existing);
    }

    output.redirect("/");
}

@endpoint
@getRoute!"/rsvp"
void rsvp(Request request, Output output) {
    // Possible responses a person can give when RSVP'ing to an event.
    enum RSVPResponse {
        attending, // signed up, counts towards event limits
        declined, // explicitly not attending, does not count towards event limits
    }

    static struct params {
        int event_id;
        RSVPResponse response;
        @(form.optional) string style;
        @(form.optional) bool messageChecked; // set once the message prompt has been shown
    }
    auto p = request.get.extract!params;
    auto ev = db.fetchUsingKey!Event(Event.init, p.event_id);
    if(ev.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid event", i"Invalid event id provided: $(p.event_id)".text);
    }
    if(currentUser.prospect && !ev.prospectsAllowed && p.response == RSVPResponse.attending) {
        output.status = 403;
        return output.messageRedirect("Not allowed", "This event is not open to prospects.");
    }
    // check if the rsvp already exists
    DataSet!PersonEvent ds;
    auto existing = db.fetchOne(select(ds).where(i"$(ds.person_id) = $(currentUser.id) AND $(ds.event_id) = $(p.event_id)"), PersonEvent.init);
    auto studentCount = db.fetchOne(select(count(ds.id)).where(i"$(ds.event_id) = $(p.event_id) AND $(ds.attending) = 1 AND $(ds.person.memberType) = $(MemberType.student)"));

    // tell the person about the change, by email and (if they opted in) Slack DM
    void notifyRsvp(string message, bool isAttending) {
        sendEventEmail(ev, message, isAttending, currentUser);
        sendEventSlack(ev, message, currentUser);
    }

    auto eventFull = ev.maxStudents > 0 && studentCount >= ev.maxStudents;

    if(existing.id != -1) {
        if(existing.attendanceRecorded)
            return output.messageRedirect("Cannot change RSVP", "You have already checked in for this event, and cannot cancel or decline it.");

        // switching between attending and declining with a message present
        // always gives the person a chance to edit the message first.
        if(!p.messageChecked && existing.message.length
                && (p.response == RSVPResponse.attending) != existing.attending) {
            import std.uri : encodeComponent;
            return output.redirect(i"/rsvpMessage?event_id=$(p.event_id)&response=$(p.response)&style=$(encodeComponent(p.style))".text);
        }

        with(RSVPResponse) final switch(p.response) {
            case attending:
                if(!existing.attending) {
                    if(eventFull) {
                        // can't now sign up for this event
                        output.status = 403;
                        return output.messageRedirect("Event Full", i"The event has reached its capacity of $(ev.maxStudents) students.".text);
                    }
                    existing.attending = true;
                    db.save(existing);
                    infof("RSVP'd for event_id:%s by %s", p.event_id, currentUser.name);
                    notifyRsvp("You have signed up for this event.", isAttending: true);
                }
                break;
            case declined:
                if(existing.attending) {
                    existing.attending = false;
                    db.save(existing);
                    infof("Declined event_id:%s by %s", p.event_id, currentUser.name);
                    notifyRsvp("You have declined this event.", isAttending: false);
                }
                break;
        }
    }
    else {
        // add the rsvp/decline
        if(p.response == RSVPResponse.attending && eventFull) {
            // can't now sign up for this event
            output.status = 403;
            return output.messageRedirect("Event Full", i"The event has reached its capacity of $(ev.maxStudents) students.".text);
        }
        db.create(PersonEvent(
                    person_id: currentUser.id,
                    event_id: p.event_id,
                    attending: p.response == RSVPResponse.attending,
                    ));
        if(p.response == RSVPResponse.attending) {
            infof("RSVP'd for event_id:%s by %s", p.event_id, currentUser.name);
            notifyRsvp("You have signed up for this event.", isAttending: true);
        } else {
            infof("Declined event_id:%s by %s", p.event_id, currentUser.name);
            notifyRsvp("You have declined this event.", isAttending: false);
        }
    }
    output.redirect(p.style.length ? "/?style=" ~ p.style : "/");
}

@endpoint
@getRoute!"/rsvpMessage"
void rsvpMessageForm(Request request, Output output) {
    static struct params {
        int event_id;
        @(form.optional) string response; // pending attending/declined change, applied after saving
        @(form.optional) string style;
    }
    auto p = request.get.extract!params;

    DataSet!PersonEvent ds;
    auto rows = db.fetch(select(ds, ds.event).where(i"$(ds.person_id) = $(currentUser.id) AND $(ds.event_id) = $(p.event_id)"));
    if(rows.empty) {
        output.status = 400;
        return output.messageRedirect("No response", "Attend or decline the event before adding a message.");
    }
    auto existing = rows.front[0];
    auto ev = rows.front[1];
    string response = p.response;
    string style = p.style;
    output.renderDiet!("editMessage.dt", currentUser, ev, existing, response, style);
}

@endpoint
@postRoute!"/performRsvpMessage"
void performRsvpMessage(Request request, Output output) {
    import std.uri : encodeComponent;
    static struct params {
        int event_id;
        @(form.optional) string response;
        @(form.optional) string style;
        @(form.optional) string message;
    }
    auto p = request.post.extract!params;
    p.message = p.message.strip;
    if(p.message.length > 50) {
        output.status = 400;
        return output.messageRedirect("Message too long", "Messages are limited to 50 characters.");
    }
    DataSet!PersonEvent ds;
    auto existing = db.fetchOne(select(ds).where(i"$(ds.person_id) = $(currentUser.id) AND $(ds.event_id) = $(p.event_id)"), PersonEvent.init);
    if(existing.id == -1) {
        output.status = 400;
        return output.messageRedirect("No response", "Attend or decline the event before adding a message.");
    }
    existing.message = p.message;
    db.save(existing);
    if(p.response == "attending" || p.response == "declined")
        return output.redirect(i"/rsvp?event_id=$(p.event_id)&response=$(p.response)&style=$(encodeComponent(p.style))&messageChecked=true".text);
    output.redirect(p.style.length ? "/?style=" ~ encodeComponent(p.style) : "/");
}

bool canViewVolunteer(int personId) {
    return currentUser.id == personId || currentUser.admin || currentUser.memberType == MemberType.mentor;
}

@endpoint
@getRoute!"/volunteer"
void volunteerPage(Request request, Output output) {
    static struct params { int id; }
    auto p = request.get.extract!params;
    auto student = db.fetchUsingKey!Person(Person.init, p.id);
    if(student.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid person", "Invalid person id specified.");
    }
    if(!canViewVolunteer(student.id)) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "You cannot view this person's volunteer hours.");
    }
    DataSet!PersonEvent ds;
    auto entries = db.fetch(select(ds.event, ds.volunteerMinutes)
        .where(i"$(ds.person_id) = $(student.id) AND $(ds.attending) = 1 AND $(ds.attendanceRecorded) = 1 AND $(ds.volunteerMinutes) <> 0")
        .orderBy(ds.event.start));
    output.renderDiet!("volunteer.dt", currentUser, student, entries);
}

@endpoint
@getRoute!"/editVolunteer"
void editVolunteerForm(Request request, Output output) {
    if(currentUser.memberType != MemberType.mentor) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only mentors can edit volunteer hours.");
    }
    static struct params { int event_id; }
    auto p = request.get.extract!params;
    auto ev = db.fetchUsingKey!Event(Event.init, p.event_id);
    if(ev.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid event", "Invalid event id provided.");
    }
    DataSet!PersonEvent ds;
    auto rows = db.fetch(select(ds.volunteerMinutes, ds.person).where(i"$(ds.event_id) = $(ev.id) AND $(ds.attending) = 1 AND $(ds.attendanceRecorded) = 1 AND $(ds.person.memberType) = $(MemberType.student)").orderBy(ds.person.name));
    output.renderDiet!("editVolunteer.dt", currentUser, ev, rows);
}

@endpoint
@postRoute!"/performEditVolunteer"
void performEditVolunteer(Request request, Output output) {
    if(currentUser.memberType != MemberType.mentor) {
        output.status = 403;
        return output.messageRedirect("Forbidden", "Only mentors can edit volunteer hours.");
    }
    int eventId = request.post.read("event_id").to!int;
    DataSet!PersonEvent ds;
    auto rows = db.fetch(select(ds).where(i"$(ds.event_id) = $(eventId) AND $(ds.attending) = 1 AND $(ds.attendanceRecorded) = 1 AND $(ds.person.memberType) = $(MemberType.student)")).array;
    // validate everything first
    int[] minutes;
    foreach(r; rows) {
        int m = request.post.read(i"minutes_$(r.person_id)".text, "0").to!int;
        if(m < 0 || m > 24 * 60) {
            output.status = 400;
            return output.messageRedirect("Invalid time", "Exceeded time limit");
        }
        minutes ~= m;
    }
    db.begin();
    scope(failure) db.rollback();
    foreach(i, ref r; rows) {
        if(r.volunteerMinutes == minutes[i]) continue;
        r.volunteerMinutes = minutes[i];
        db.save(r);
        infof("Set volunteer minutes=%s for person_id:%s event_id:%s by %s", r.volunteerMinutes, r.person_id, eventId, currentUser.name);
    }
    db.commit();
    output.redirect("/");
}

@endpoint
@getRoute!"/checkIn"
void checkIn(Request request, Output output) {
    import std.format;
    static struct params {
        @(form.optional) int location_id = -1;
        @(form.optional) int event_id = -1;
        @(form.optional) bool askToConfirm = false;
    }
    DataSet!PersonEvent ds;
    auto p = request.get.extract!params;
    auto today = cast(Date)getTime();
    if(p.location_id != -1) {
        // The person is checking in to all events today at this location
        auto bq = select().where(i"$(ds.person_id) = $(currentUser.id) AND $(ds.event.location_id) = $(p.location_id) AND date($(ds.event.start)) = $(today) AND $(ds.attending) = $(true)");
        auto eventInfo = db.fetchOne(bq.select(count(ds.id), exprCol!(Nullable!long)("SUM(", ds.attendanceRecorded, ")")));
        if(eventInfo[0] == 0) {
            return output.messageRedirect("Invalid checkin", format("No events at location %s, please RSVP for an event here before attempting to check in.", db.fetchUsingKey!Location(p.location_id).name));
        }
        else if(eventInfo[1] == eventInfo[0]) {
            return output.messageRedirect("Already checked in", "You have already checked in for today's event(s). No need to checkin again");
        }
        if(p.askToConfirm) {
            // preview all the events that should be confirmed
            auto events = db.fetch(bq.select(ds.event, ds.attendanceRecorded)).array;
            auto location = db.fetchUsingKey!Location(p.location_id);
            return output.renderDiet!("confirmCheckin.dt", events, location, currentUser);
        }
        db.perform(set(ds.attendanceRecorded, true.param).where(ds.person_id, " = ", currentUser.id.param, " AND ", ds.event.location_id, " = ", p.location_id.param, " AND date(", ds.event.start, ") = ", today.param, " AND ", ds.attending, " = ", true.param));
        infof("Checked in %s to all events today at location_id:%s", currentUser.name, p.location_id);
        return output.messageRedirect("Checked in", "Thanks for checking in for today's event(s)!");
    } else if(p.event_id != -1) {
        auto events = db.fetch(select(ds.event, ds.attendanceRecorded, ds.event.location).where(i"$(ds.person_id) = $(currentUser.id) AND $(ds.event.id) = $(p.event_id) AND $(ds.attending) = $(true)")).array;
        if(events.length == 0) {
            return output.messageRedirect("Invalid checkin", format("You have not signed up for event %s, please RSVP before attempting to check in.", db.fetchUsingKey!Event(p.event_id).title));
        }
        if(events[0][0].start.date > today)
        {
            // You cannot check in for an event that is in the future
            return output.messageRedirect("Invalid checkin", format("Event %s is in the future, please wait for the event to start before checking in.", events[0][0].title));
        }
        if(events[0][1]) {
            // already checked in.
            return output.messageRedirect("Already checked in", "You have already checked in for this event. No need to checkin again");
        }
        if(p.askToConfirm) {
            auto location = events[0][2];
            return output.renderDiet!("confirmCheckin.dt", events, location, currentUser);
        }
        db.perform(set(ds.attendanceRecorded, true.param).where(ds.person_id, " = ", currentUser.id.param, " AND ", ds.event_id, " = ", p.event_id.param, " AND ", ds.attending, " = ", true.param));
        infof("Checked in %s to event_id:%s", currentUser.name, p.event_id);
        return output.redirect("/");
    } else {
        output.status = 400;
        output.write("You must supply either an event id or a location id to checkin");
    }
}

// Take Attendance: a mentor checks students in to (or out of) an event. The
// mentor must be attending the event and already checked in themselves, and
// the event must have started. Returns null when allowed, or the reason it is
// not.
string takeAttendanceDenied(ref const Event ev) {
    import std.format;
    if(currentUser.memberType != MemberType.mentor)
        return "Only mentors can take attendance.";
    if(ev.start.date > cast(Date)getTime())
        return format("Event %s has not started yet, attendance cannot be taken.", ev.title);
    DataSet!PersonEvent ds;
    auto mine = db.fetchOne(select(ds).where(i"$(ds.person_id) = $(currentUser.id) AND $(ds.event_id) = $(ev.id) AND $(ds.attending) = $(true)"), PersonEvent.init);
    if(mine.id == -1 || !mine.attendanceRecorded)
        return format("You must be attending and checked in to event %s before taking attendance.", ev.title);
    return null;
}

@endpoint
@getRoute!"/takeAttendance"
void takeAttendanceForm(Request request, Output output) {
    static struct params {
        int event_id;
        @(form.optional) string style;
    }
    auto p = request.get.extract!params;
    auto ev = db.fetchUsingKey!Event(Event.init, p.event_id);
    if(ev.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid event", "Invalid event id provided.");
    }
    auto reason = takeAttendanceDenied(ev);
    if(reason.length) {
        output.status = 403;
        return output.messageRedirect("Not allowed", reason);
    }
    DataSet!PersonEvent ds;
    auto rows = db.fetch(select(ds.attendanceRecorded, ds.person).where(i"$(ds.event_id) = $(ev.id) AND $(ds.attending) = 1 AND $(ds.person.memberType) = $(MemberType.student)").orderBy(ds.person.name)).array;
    auto style = p.style;
    output.renderDiet!("takeAttendance.dt", currentUser, ev, rows, style);
}

@endpoint
@postRoute!"/performTakeAttendance"
void performTakeAttendance(Request request, Output output) {
    import std.algorithm : canFind, map;
    import std.array : array;
    auto eventId = request.post.read("event_id", "-1").to!int;
    auto style = request.post.read("style", "");
    auto ev = db.fetchUsingKey!Event(Event.init, eventId);
    if(ev.id == -1) {
        output.status = 400;
        return output.messageRedirect("Invalid event", "Invalid event id provided.");
    }
    auto reason = takeAttendanceDenied(ev);
    if(reason.length) {
        output.status = 403;
        return output.messageRedirect("Not allowed", reason);
    }
    // checked boxes arrive as repeated "present" values holding the person id
    auto present = request.post.readAll("present").map!(to!int).array;
    DataSet!PersonEvent ds;
    auto rows = db.fetch(select(ds).where(i"$(ds.event_id) = $(ev.id) AND $(ds.attending) = 1 AND $(ds.person.memberType) = $(MemberType.student)")).array;
    db.begin();
    scope(failure) db.rollback();
    foreach(ref r; rows) {
        bool here = present.canFind(r.person_id);
        if(r.attendanceRecorded == here) continue;
        r.attendanceRecorded = here;
        db.save(r);
        infof("%s person_id:%s for event_id:%s by %s", here ? "Checked in" : "Removed check-in of", r.person_id, eventId, currentUser.name);
    }
    db.commit();
    output.redirect(style.length ? "/?style=" ~ style : "/");
}

@endpoint
@getRoute!"/assets/css/index.css"
void indexCss(Request request, Output output) {
    output.serveStaticFile("views/index.css", "text/css; charset=utf-8");
}

@endpoint
@getRoute!"/assets/css/alarmcal.css"
void alarmcalCss(Request request, Output output) {
    output.serveStaticFile("views/alarmcal.css", "text/css; charset=utf-8");
}

@endpoint
@getRoute!"/assets/js/eventpopup.js"
void eventPopupJs(Request request, Output output) {
    output.serveStaticFile("views/eventpopup.js", "text/javascript; charset=utf-8");
}

@endpoint
@getRoute!"/assets/img/gear.svg"
void gearSvg(Request request, Output output) {
    output.serveStaticFile("views/gear.svg", "image/svg+xml");
}

@endpoint
@getRoute!"/assets/js/autorefresh.js"
void autoRefreshJs(Request request, Output output) {
    output.serveStaticFile("views/autorefresh.js", "text/javascript; charset=utf-8");
}

// Slack Events API endpoint. Not behind login (see checkSession's allowlist);
// instead every request must carry a valid Slack signature.
@endpoint
@postRoute!"/slack/events"
void slackEvents(Request request, Output output) {
    import alarmcal.slack : verifySlackRequest, handleSlackPayload;
    auto body = request.body.data;
    if(!verifySlackRequest(request.header.read("x-slack-request-timestamp", ""),
                request.header.read("x-slack-signature", ""), body)) {
        output.status = 403;
        return output.write("Unauthorized!");
    }
    output.status = 200;
    // Slack retries (and flags them with this header) if we are slow to
    // answer. The original delivery is already being handled, so don't repeat it.
    if(request.header.read("x-slack-retry-num", "").length) {
        return output.write("ok");
    }
    output.addHeader("content-type", "text/plain");
    output.write(handleSlackPayload(body.idup));
}

@endpoint
@getRoute!"/poke"
void processPoke(Request request, Output output) {
    if(request.header.read("x-alarmcal-poke-secret", "") != (cast()&config).notifications.alarmcalSecret) {
        output.status = 403;
        return output.write("Unauthorized!");
    }
    output.status = 200;
    output.write("Poked\n");
    // poke any notifications
    handlePoke();
}

/* The default configuration is used if you do not implement this function.*/

@onServerInit ServerinoConfig configure()
{
    return ServerinoConfig
        .create()
        .addListener("127.0.0.1", 8080)
        .setWorkers(1);

        // You can set many other options here. For example:
        // .setMaxRequestTime(1.seconds)
        // .setMaxRequestSize(1024*1024); // 1 MB
        // .setWorkers(10); // To set a fixed number of workers.
        // Many other options are available: https://trikko.github.io/serverino/serverino/config/ServerinoConfig.html
}
