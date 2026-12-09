module alarmcal.notifications;
import alarmcal.db;
import alarmcal.app : db, getTime, EventInfo;
import alarmcal.mail;

import postino : Email;
import std.concurrency;
import std.logger;
import std.datetime;
import std.array;
import std.algorithm;
import core.time;
import std.range;

import serverino;

import iopipe.json.serialize : optional;

import sqlbuilder.dataset;
import sqlbuilder.dialect.sqlite;

struct NotificationConfig {
    string alarmcalSecret;
    @optional int periodSeconds = 60;
}

struct Shutdown { }

struct SendEmail {
    Email email;
}

struct SendSlack {
    string channel; // channel ID, or user ID for a DM
    string text;
    string blocks; // optional Block Kit JSON array
}

Tid notificationTid;

private ref const(NotificationConfig) config() {
    import alarmcal.app : appconfig = config;
    return *cast(const(NotificationConfig)*)&appconfig.notifications;
}

void notificationThread() {
    import core.time;
    bool exiting = false;
    // The time covered by the last successful poke. This lives here, in the
    // main process, because workers are recycled.
    auto previousPoke = cast(DateTime)getTime();
    // don't do pokes inside the worker
    auto lastPoke = MonoTime.currTime;
    Duration period = ServerinoProcess.isWorker ? Duration.max / 2 : config.periodSeconds.seconds;
    Duration sleepTime = period;
    while(!exiting) {
        receiveTimeout(sleepTime,
            (Shutdown s) { exiting = true; },
            (shared(SendEmail) sem) { handle(cast(SendEmail)sem); },
            (SendSlack ss) { handle(ss); },
        );
        auto cur = MonoTime.currTime;
        auto elapsed = cur - lastPoke;
        if(!exiting && elapsed >= period) {
            auto now = cast(DateTime)getTime();
            // on failure, the next poke covers this time range as well
            if(poke(previousPoke, now))
                previousPoke = now;
            lastPoke = cur;
            sleepTime = period;
        }
        else {
            // adjust sleep time for next receive call
            sleepTime = period - elapsed;
        }
    }
}

void dispatchEmail(Email email) {
    if(notificationTid is Tid.init) {
        // no notification thread stored, send it right now.
        sendEmail(email);
    }
    else {
        // ask the notification thread to send it.
        notificationTid.send(cast(shared)SendEmail(email));
    }
}

private void handle(SendEmail sem) {
    sendEmail(sem.email);
}

/**
 * Send a Slack message to a channel ID, or to a user ID as a DM. Like
 * dispatchEmail, the actual API call happens on the notification thread so
 * request workers never block on Slack. Does nothing if Slack isn't configured.
 */
void dispatchSlack(string channel, string text, string blocks = null) {
    import alarmcal.slack : slackEnabled;
    if(!slackEnabled)
        return;
    if(notificationTid is Tid.init)
        handle(SendSlack(channel, text, blocks));
    else
        notificationTid.send(SendSlack(channel, text, blocks));
}

/**
 * DM a person about an event, if they are linked to Slack and haven't opted
 * out of Slack notifications.
 */
void sendEventSlack(Event event, string message, Person recipient) {
    import alarmcal.app : appconfig = config;

    if(recipient.slack_id.isNull || !recipient.slackNotifications)
        return;
    dispatchSlack(recipient.slack_id.get, eventSlackText(event, message,
            appconfig.host, "Manage your participation on alarmcal"));
}

/// Slack message text (mrkdwn) describing an event, followed by a link.
private string eventSlackText(in Event event, string message, string url, string linkText) {
    import alarmcal.dietutils : fullDatePrinter, timePrinter;
    import alarmcal.formudas : toTitle;
    import alarmcal.slack : slackEscape;
    import std.conv : to, text;

    // Slack's mrkdwn treats these as control characters
    return i"$(slackEscape(message))
*$(slackEscape(event.title))* ($(toTitle(event.type.to!string)) event)
$(event.start.date.fullDatePrinter), $(event.start.timeOfDay.timePrinter) - $(event.end.timeOfDay.timePrinter)
<$(url)|$(linkText)>".text;
}

private void handle(SendSlack ss) {
    import alarmcal.slack : postMessage;
    // a Slack failure must never kill the notification thread
    try
        postMessage(ss.channel, ss.text, ss.blocks);
    catch(Exception e)
        errorf("Could not send Slack message to %s: %s", ss.channel, e.msg);
}

/**
 * Ask a worker to handle the notifications due in the range (previous, current].
 * Returns false if the range should be sent again.
 */
private bool poke(DateTime previous, DateTime current) {
    import std.net.curl;
    import std.conv : text;

    auto conn = HTTP(text("http://127.0.0.1:8080/poke?previous=", previous.toISOExtString,
            "&current=", current.toISOExtString));
    conn.addRequestHeader("x-alarmcal-poke-secret", config.alarmcalSecret);
    // need this, or the output gets written by curl to stdout
    conn.onReceive = (data) => data.length;
    // a failure here must never kill the notification thread
    try
        conn.perform();
    catch(CurlException e) {
        errorf("Could not send poke message: %s", e.msg);
        return false;
    }
    auto code = conn.statusLine.code;
    if(code != 200)
        errorf("Could not send poke message: %s", conn.statusLine);
    // after a 500, some notifications may already have been sent, so don't
    // repeat the range.
    return code == 200 || code == 500;
}

/// Send the notifications that became due in the range (previous, current].
public void handlePoke(DateTime previous, DateTime current) {
    auto curdate = current.date;
    DataSet!Event evds;

    // DM attendees about any event that has started since the previous poke.
    sendStartingAlerts(previous, current);

    if(curdate != previous.date) {
        // at the beginning of each day, email everyone who is signed up about
        // the events that are happening that day.
        auto events = db.fetch(select(evds).where(i"date($(evds.start)) = date($(curdate))")).array;
        foreach(ev; events) {
            sendEventEmail(ev, "This event is occurring today!", true);
        }

        // warn the team on Slack about any of today's events that can't
        // happen without more attendees.
        sendShortfallAlerts(events);

        // at the beginning of Sunday, email students and mentors about the
        // week ahead (Monday through the following Sunday, i.e. excluding
        // today and including next Sunday).
        if(curdate.dayOfWeek == DayOfWeek.sun) {
            sendWeeklyDigest(curdate);
        }
    }
}

/**
 * Events starting in the range (after, upTo], paired with each person who
 * should be told: attending, not yet checked in, active, and linked to Slack
 * with notifications turned on.
 */
private auto startingAttendees(ref Database database, DateTime after, DateTime upTo) {
    DataSet!Event evds;
    // each person's alert time is the event start minus their slackEventAlertOffset (in minutes)
    auto eventSQL = select(evds, evds.people.person)
        .where(i"datetime($(evds.start), '-' || $(evds.people.person.slackEventAlertOffset) || ' minutes') > datetime($(after)) AND datetime($(evds.start), '-' || $(evds.people.person.slackEventAlertOffset) || ' minutes') <= datetime($(upTo))") // alert time in range
        .where(i"$(evds.people.attending) = 1 AND $(evds.people.attendanceRecorded) = 0") // is attending and hasn't checked in.
        .where(i"$(evds.people.person.active) = 1 AND $(evds.people.person.slackNotifications) = 1 AND $(evds.people.person.slack_id) IS NOT NULL"); // active user with slack id and notifications turned on.
    return database.fetch(eventSQL);
}

private void sendStartingAlerts(DateTime after, DateTime upTo) {
    import alarmcal.app : appconfig = config;
    import alarmcal.slack : slackEnabled;
    import std.conv : text;

    if(!slackEnabled)
        return;

    foreach(ev, recipient; startingAttendees(db, after, upTo)) {
        // askToConfirm so that merely following the link doesn't check anyone in
        auto url = i"$(appconfig.host)/checkIn?event_id=$(ev.id)&askToConfirm=true".text;
        auto offset = recipient.get.slackEventAlertOffset;
        auto intro = offset == AlertOffset.onTime ? ":alarm_clock: This event is starting now!"
            : i":alarm_clock: This event is starting in $(cast(int)offset) minutes!".text;
        auto message = eventSlackText(ev, intro, url, "Check in");
        dispatchSlack(recipient.get.slack_id.get, message);
    }
}

private void sendWeeklyDigest(Date weekStartExclusive) {
    auto weekEnd = weekStartExclusive + 7.days;

    DataSet!Event evds;
    auto weekEvents = db.fetch(select(evds)
        .where(i"date($(evds.start)) > date($(weekStartExclusive)) AND date($(evds.start)) <= date($(weekEnd))")
        .orderBy(evds.start, evds.id))
        .map!(ev => EventInfo(ev))
        .array;

    if(weekEvents.length == 0)
        return;

    DataSet!PersonEvent peds;
    foreach(ref we; weekEvents) {
        we.attendees = db.fetch(select(peds).where(i"$(peds.event_id) = $(we.event.id) AND $(peds.attending) = 1")).array;
    }

    DataSet!Person pds;
    auto recipQuery = select(pds)
        .where(i"$(pds.active) = 1 AND ($(pds.memberType) = $(MemberType.student) OR $(pds.memberType) = $(MemberType.mentor))");

    foreach(recipient; db.fetch(recipQuery)) {
        sendWeeklyDigestEmail(recipient, weekEvents);
    }
}

/// How many more attendees of each kind an event needs to meet its minimums.
struct EventShortfall {
    int students;
    int adults;
    bool needsMentor;
    bool any() const => students > 0 || adults > 0 || needsMentor;
}

/**
 * Compare an event's minimums against the member types of the people attending.
 * An event that requires adults also requires at least one of them to be a
 * mentor (see Event.minAdults); a parent can't fill that slot.
 */
EventShortfall eventShortfall(R)(in Event ev, R memberTypes) if (isInputRange!R && is(ElementType!R == MemberType)) {
    auto result = EventShortfall(
        students: ev.minStudents,
        adults: ev.minAdults,
        needsMentor: ev.minAdults > 0
    );
    foreach(mt; memberTypes) {
        with(MemberType) final switch(mt) {
            case student:
                result.students = max(0, result.students - 1);
                break;
            case mentor:
                result.needsMentor = false;
                goto case parent;
            case parent:
                result.adults = max(0, result.adults - 1);
                break;
        }
    }
    return result;
}

/// Slack message text (mrkdwn) announcing that an event is short of attendees.
string shortfallMessage(in Event ev, string locationName, EventShortfall sf) {
    import alarmcal.dietutils : fullDatePrinter, timePrinter;
    import alarmcal.slack : slackEscape;
    import std.format : formattedWrite;
    import std.array : Appender;

    assert(sf.any());

    Appender!string needs;
    needs.formattedWrite(":warning: *%s* today (%s, %s - %s",
            slackEscape(ev.title), ev.start.date.fullDatePrinter, ev.start.timeOfDay.timePrinter, ev.end.timeOfDay.timePrinter);
    if(locationName.length)
        needs.formattedWrite(" at %s", slackEscape(locationName));
    needs ~= ") cannot happen without more attendees. Still needed: ";

    if(sf.students > 0)
        needs.formattedWrite("%s more student%s", sf.students, sf.students > 1 ? "s" : "");
    if(sf.adults > 0) {
        needs.formattedWrite("%s%s more adult%s", sf.students > 0 ? ", " : "", sf.adults, sf.adults > 1 ? "s" : "");
        if(sf.needsMentor) {
            needs ~= (sf.adults == 1 ? " (must be a mentor)" : " (at least one a mentor)");
        }
    }
    else if(sf.needsMentor)
        needs.formattedWrite("%sa mentor", sf.students > 0 ? ", " : "");

    needs ~= ".";
    return needs.data;
}

private void sendShortfallAlerts(Event[] events) {
    import alarmcal.app : appconfig = config, locationDisplayName;
    import alarmcal.slack : slackEnabled;

    auto channel = appconfig.slack.eventAlertChannel;
    if(!slackEnabled || channel.length == 0)
        return;

    DataSet!PersonEvent peds;
    DataSet!Location lds;
    foreach(ev; events) {
        auto types = db.fetch(select(peds.person.memberType).where(i"$(peds.event_id) = $(ev.id) AND $(peds.attending) = 1"));
        auto sf = eventShortfall(ev, types);
        if(!sf.any)
            continue;
        auto loc = db.fetchOne(select(lds).where(i"$(lds.id) = $(ev.location_id)"), Location.init);
        dispatchSlack(channel, shortfallMessage(ev, loc.locationDisplayName, sf));
    }
}

unittest {
    with(MemberType) {
        Event ev;
        ev.minStudents = 3;
        ev.minAdults = 2;

        auto sf = eventShortfall(ev, [student, parent]);
        assert(sf == EventShortfall(2, 1, true));
        sf = eventShortfall(ev, [student, student, student, mentor, parent]);
        assert(!sf.any);
        // enough adults, but none are mentors
        sf = eventShortfall(ev, [student, student, student, parent, parent]);
        assert(sf == EventShortfall(0, 0, true));
        // extra students don't count as adults
        sf = eventShortfall(ev, [student, student, student, student, student, mentor]);
        assert(sf == EventShortfall(0, 1, false));

        // no minimums: never short, no mentor required
        assert(!eventShortfall(Event.init, MemberType[].init).any);
    }

    Event ev;
    ev.title = "Shop <day>";
    ev.start = DateTime(2026, 11, 26, 18, 0, 0);
    ev.end = DateTime(2026, 11, 26, 20, 30, 0);
    auto msg = shortfallMessage(ev, "Shop", EventShortfall(2, 1, true));
    assert(msg.canFind("*Shop &lt;day&gt;*"), msg);
    assert(msg.canFind(" at Shop)"), msg);
    assert(msg.canFind("Still needed: 2 more students, 1 more adult (must be a mentor)."), msg);
    assert(shortfallMessage(ev, "", EventShortfall(1, 0, true)).canFind("Still needed: 1 more student, a mentor."));
    assert(shortfallMessage(ev, "", EventShortfall(0, 2, true)).canFind("2 more adults (at least one a mentor)."));
}

unittest {
    auto database = Database(":memory:");
    database.execute(createTableSql!(Person, true));
    database.execute(createTableSql!(Location, true));
    database.execute(createTableSql!(Event, true));
    database.execute(createTableSql!(PersonEvent, true));

    Location loc;
    database.create(loc);
    Event ev;
    ev.title = "Shop <day>";
    ev.location_id = loc.id;
    ev.start = DateTime(2026, 11, 26, 18, 0, 0);
    ev.end = DateTime(2026, 11, 26, 20, 30, 0);
    database.create(ev);

    void signUp(string name, bool attending = true, bool checkedIn = false, bool active = true,
            string slackId = null, bool slackNotifications = true) {
        Person p;
        p.name = name;
        p.email = name ~ "@example.com";
        p.active = active;
        p.slackNotifications = slackNotifications;
        if(slackId.length)
            p.slack_id = slackId;
        database.create(p);
        PersonEvent pe;
        pe.person_id = p.id;
        pe.event_id = ev.id;
        pe.attending = attending;
        pe.attendanceRecorded = checkedIn;
        database.create(pe);
    }
    signUp("expected", slackId: "U1");
    signUp("noslack");
    signUp("optedout", slackId: "U2", slackNotifications: false);
    signUp("declined", attending: false, slackId: "U3");
    signUp("checkedin", checkedIn: true, slackId: "U4");
    signUp("inactive", active: false, slackId: "U5");

    string[] who(DateTime after, DateTime upTo) {
        return startingAttendees(database, after, upTo).map!(r => r[1].get.name).array;
    }

    auto before = DateTime(2026, 11, 26, 17, 59, 0);
    auto later = DateTime(2026, 11, 26, 18, 1, 0);
    // an event is picked up by exactly one of two adjacent poke windows,
    // and only the people who should be told are returned.
    assert(who(before, ev.start) == ["expected"]);
    assert(who(ev.start, later) == []);
    assert(who(before - 1.minutes, before) == []);

    auto msg = eventSlackText(ev, "Starting!", "https://example.com/x", "Check in");
    assert(msg.canFind("*Shop &lt;day&gt;*"), msg);
    assert(msg.canFind("<https://example.com/x|Check in>"), msg);
}
