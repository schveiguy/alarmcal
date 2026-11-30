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
    // this will just init the original poke time.
    poke();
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
            poke();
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
    import alarmcal.dietutils : fullDatePrinter, timePrinter;
    import alarmcal.formudas : fieldNameToCapitals;
    import alarmcal.slack : slackEscape;
    import std.conv : to, text;

    if(recipient.slack_id.isNull || !recipient.slackNotifications)
        return;
    // Slack's mrkdwn treats these as control characters
    dispatchSlack(recipient.slack_id.get, i"$(slackEscape(message))
*$(slackEscape(event.title))* ($(fieldNameToCapitals(event.type.to!string)) event)
$(event.start.date.fullDatePrinter), $(event.start.timeOfDay.timePrinter) - $(event.end.timeOfDay.timePrinter)
<$(appconfig.host)|Manage your participation on alarmcal>".text);
}

private void handle(SendSlack ss) {
    import alarmcal.slack : postMessage;
    // a Slack failure must never kill the notification thread
    try
        postMessage(ss.channel, ss.text, ss.blocks);
    catch(Exception e)
        errorf("Could not send Slack message to %s: %s", ss.channel, e.msg);
}

private void poke() {
    import std.net.curl;

    auto conn = HTTP("http://127.0.0.1:8080/poke");
    conn.addRequestHeader("x-alarmcal-poke-secret", config.alarmcalSecret);
    // need this, or the output gets written by curl to stdout
    conn.onReceive = (data) => data.length;
    conn.perform();
    if(conn.statusLine.code != 200) {
        errorf("Could not send poke message: %s", conn.statusLine);
    }
}

SysTime lastHandledPoke;

public void handlePoke() {
    auto current = getTime();
    scope(exit) lastHandledPoke = current;

    // on first run, just get the time and exit.
    if(lastHandledPoke == SysTime.init)
        return;

    auto curdate = cast(Date)current;
    DataSet!Event evds;

    if(curdate != cast(Date)lastHandledPoke) {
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
