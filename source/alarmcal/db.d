module alarmcal.db;

import alarmcal.app : getTime;

import sqlbuilder.uda;
import sqlbuilder.dataset;
import sqlbuilder.dialect.sqlite;
import sqlbuilder.types;

import std.datetime;
import std.digest.md;
import std.logger;
import std.format;
static import std.file;
import std.typecons;
import std.exception;

import d2sqlite3;

public import d2sqlite3 : Database;

import serverino;

import alarmcal.formudas;

enum databaseName = "caldata.sqlite";

struct AutoClosingDatabase {
    Database db;
    bool initialized;

    void opAssign(Database db) {
        destroy(this);
        this.db = db;
        initialized = true;
    }

    ~this() {
        if(initialized)
        {
            db.close();
            initialized = false;
        }
    }

    alias db this;

    // no copying.
    @disable this(this);
}

enum MemberType {
    student,
    parent,
    mentor
}

enum AlertOffset {
    onTime = 0,
    fifteenMinutes = 15,
    thirtyMinutes = 30,
    oneHour = 60,
}

struct Person
{
    @primaryKey @autoIncrement int id = -1;
    MemberType memberType;
    @noform @sensitive @showInTable Nullable!string invitation_id;
    @noform Nullable!string reset_password_id;
    @noform Nullable!DateTime reset_password_time;
    string name;
    @unique @colType("TEXT COLLATE NOCASE") string email;
    @password @label("Password") string password_hash;
    bool admin;
    bool active = true;
    bool prospect; // has not yet joined the team; limited to prospect-friendly events, and cannot see other attendees
    @noform @sensitive @showInTable Nullable!string slack_id; // Slack user ID, set by the `/link` Slack command
    bool slackNotifications = true; // DM this person about their events (only if linked)
    AlertOffset slackEventAlertOffset = AlertOffset.onTime; // how long before an event starts to send the Slack starting alert

    static @mapping("person_id") @refersTo!PersonEvent Relation events;
}

struct Location
{
    @primaryKey @autoIncrement int id = -1;
    string name; // empty for ad hoc locations
    @adhocField string address; // a street address, or an http(s):// URL for online meetings
    @noform bool adhoc; // created by a single event (or series), hidden from the location list and event location choices

    static @mapping("location_id") @refersTo!Event Relation events;
}

enum EventType {
    shop,
    outreach,
    competition,
    offseasonCompetition,
    recreation,
    fundraising
}

struct Event
{
    @primaryKey @autoIncrement int id = -1;
    @noform @refersTo!Event("originalEvent") Nullable!int tag_id;
    string title;
    DateTime start;
    @timeOnly DateTime end;
    @mustReferTo!Location("location") @dbenum!Location int location_id;
    EventType type;
    int maxStudents; // limit to how many students can attend, 0 = no limit.
    int minStudents; // minimum students required to hold the event.
    int minAdults; // minimum adults required to hold the event (if > 0, at least one must be a mentor)
    bool prospectsAllowed; // whether prospects may RSVP to this event
    static @mapping("event_id") @refersTo!PersonEvent Relation people;
    static @mapping("tag_id", "tag_id") @refersTo!Event Relation repeatedEvents;
}

import std.traits;
static assert(hasUDA!(Event.location_id, dbenum));

struct PersonEvent
{
    @primaryKey @autoIncrement int id = -1; // needed for updating.
    @mustReferTo!Person("person") int person_id;
    @mustReferTo!Event("event") int event_id;
    int volunteerMinutes;
    string message;
    bool attendanceRecorded;
    bool attending = true; // false if the person has explicitly declined the event
}

struct MigrationRecord
{
    @primaryKey @autoIncrement long migrationid = -1;
    DateTime appliedDate;
    string md5hash; // hash of the migration, all applied migrations MUST MATCH
}

struct Session
{
    @primaryKey @autoIncrement long id = -1;
    @mustReferTo!Person("person") int person_id;
    @unique string tokenHash; // SHA-256 hex digest of the raw session token; raw token is never stored
    DateTime expires;
    DateTime created;
}

// set to true if newly created sqlite database, all migrations are
// assumed to be applied.
bool assumeAllMigrations;

// helper function to get all values by name as if it were a database enum type.
T[] getDBEnumValues(T)() {
    auto db = openDB();
    DataSet!T ds;
    import std.array;
    auto query = select(ds);
    // ad hoc locations are not offered as common choices
    static if(__traits(hasMember, T, "adhoc"))
        query = query.where(ds.adhoc, " = ", false.param);
    return db.fetch(query.orderBy(ds.name)).array;
}

Database openDB()
{
    auto db = Database(databaseName);
    if(db.execute("SELECT COUNT(*) FROM sqlite_master").oneValue!long == 0)
    {
        info("Empty database, creating tables...");
        db.execute(createTableSql!(Person, true));
        db.execute(createTableSql!(Location, true));
        db.execute(createTableSql!(Event, true));
        db.execute(createTableSql!(PersonEvent, true));
        db.execute(createTableSql!(Session, true));
        db.execute(createTableSql!(MigrationRecord, true));
        assumeAllMigrations = true;
    }
    return db;
}

struct MigrationComponent
{
    void delegate(Database) operation;
    string statement;

    this(void delegate(Database) operation)
    {
        this.operation = operation;
    }

    this(string statement)
    {
        this.statement = statement;
    }


    void apply(Database db)
    {
        if(operation is null)
            db.execute(statement);
        else
            operation(db);
    }

    void doMD5(ref MD5 md5) @safe
    {
        if(operation !is null)
        {
            // put something in there to denote a delegate is present here.
            ubyte[2] data = [0xaa, 0x55];
            md5.put(data[]);
        }
        else
        {
            md5.put(cast(const(ubyte[]))statement);
        }
    }
}

struct Migration
{
    string name;
    MigrationComponent[] items;
    bool applied;

    void add(void delegate(Database) operation)
    {
        items ~= MigrationComponent(operation);
    }

    void add(string statement)
    {
        items ~= MigrationComponent(statement);
    }


    string getMD5() @safe
    {
        MD5 md5;
        foreach(ref it; items)
            it.doMD5(md5);
        md5.put(cast(const(ubyte)[])name);
        auto result = md5.finish;
        return format("%(%02x%)", result[]);
    }
}

void applyMigrations()
{
    Migration[] migrations = [
        addRepeatEventTags(),
        addSessionTable(),
        addPersonInvitations(),
        addPersonPasswordReset(),
        addPersonEventAttending(),
        addPersonActive(),
        addPersonProspect(),
        addEventProspectsAllowed(),
        makePersonEmailCaseInsensitive(),
        addPersonSlack(),
        addPersonEventVolunteerAndMessage(),
        addLocationAdhoc(),
        addPersonAlertOffset(),
    ];

    auto db = openDB();

    // first, ensure the migration table itself exists
    db.execute(createTableSql!(MigrationRecord, true, true));

    DataSet!MigrationRecord mds;

    bool unapplied = false;
    foreach(idx, ref m; migrations)
    {
        auto existing = db.fetchUsingKey(MigrationRecord.init, idx + 1);
        if(existing.migrationid != -1)
        {
            auto md5hash = m.getMD5;
            if(existing.md5hash != md5hash)
            {
                throw new Exception(format("MD5 hash of migration id %d does not match, expected `%s`, got `%s`", idx + 1, md5hash, existing.md5hash));
            }
            if(unapplied)
            {
                throw new Exception(format("migration id %d has been applied, but a prior migration has not been!", idx + 1));
            }
            m.applied = true;
        }
        else
        {
            unapplied = true;
        }
    }

    // all existing migrations are valid. Now apply any migrations that need to be added.
    if(!unapplied)
        // no unapplied migrations.
        return;
    // there are some unapplied migrations. First, copy the database file as a backup.
    db.close();
    auto appliedDate = cast(DateTime)getTime();
    string backupDBName = format("migration_backup_%s_%s", appliedDate.toISOString, databaseName);
    if(std.file.exists(backupDBName)) {
        // wait 5 seconds, then attempt another db name.
        info("Migration collision, pausing for 5 seconds to avoid overwriting prior backup!");
        import core.thread, core.time;
        Thread.sleep(5.seconds);
        appliedDate = cast(DateTime)getTime();
        backupDBName = format("migration_backup_%s_%s", appliedDate.toISOString, databaseName);
        enforce(!std.file.exists(backupDBName), "Migration file still colliding, exiting to avoid overwriting prior backup!");
    }
    std.file.copy(databaseName, backupDBName);
    db = Database(databaseName);
    scope(failure)
    {
        db.close();
        info("Reverting database migrations...");
        std.file.copy(backupDBName, databaseName);
    }
    foreach(idx, ref m; migrations)
    {
        if(m.applied)
            continue;
        if(assumeAllMigrations)
        {
            infof("Assuming migration %s - %s is applied", idx + 1, m.name);
        }
        else
        {
            infof("Applying migration %s - %s", idx + 1, m.name);
            foreach(ref it; m.items)
                it.apply(db);
        }

        // the migration was applied, add it to the database
        MigrationRecord mr;
        mr.migrationid = idx + 1;
        mr.appliedDate = appliedDate;
        mr.md5hash = m.getMD5;
        db.create(mr);
    }
}

Migration addRepeatEventTags()
{
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Event ADD COLUMN tag_id INTEGER DEFAULT NULL`);
    return result;
}

Migration addSessionTable()
{
    // NOTE: this struct intentionally duplicates the live Session struct's
    // definition as of when this migration was written. Do NOT change it to
    // reference the module-level Session directly: future changes to Session
    // must not alter what this migration executes. The name matches on
    // purpose so the generated table name is "Session"; this local struct
    // shadows the module-level one within this function.
    static struct Session
    {
        @primaryKey @autoIncrement long id = -1;
        @mustReferTo!Person("person") int person_id;
        @unique string tokenHash;
        DateTime expires;
        DateTime created;
    }

    Migration result;
    result.name = __FUNCTION__;
    result.add((Database db) { db.execute(createTableSql!(Session, true));});
    return result;
}

Migration addPersonInvitations() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Person ADD COLUMN invitation_id TEXT DEFAULT NULL`);
    return result;
}

Migration addPersonPasswordReset() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Person ADD COLUMN reset_password_id TEXT DEFAULT NULL`);
    result.add(`ALTER TABLE Person ADD COLUMN reset_password_time TEXT DEFAULT NULL`);
    return result;
}

Migration addPersonEventAttending() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE PersonEvent ADD COLUMN attending INTEGER NOT NULL DEFAULT 1`);
    return result;
}

Migration addPersonActive() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Person ADD COLUMN active INTEGER NOT NULL DEFAULT 1`);
    return result;
}

Migration addPersonProspect() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Person ADD COLUMN prospect INTEGER NOT NULL DEFAULT 0`);
    return result;
}

Migration addEventProspectsAllowed() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Event ADD COLUMN prospectsAllowed INTEGER NOT NULL DEFAULT 0`);
    return result;
}

Migration makePersonEmailCaseInsensitive() {
    // SQLite cannot alter a column's collation in place, so rebuild the table.
    // The new table is created under a temporary name and renamed after the old
    // one is dropped, so the foreign keys in PersonEvent and Session (which
    // refer to "Person" by name) are left untouched.
    Migration result;
    result.name = __FUNCTION__;

    struct Person_new
    {
        @primaryKey @autoIncrement int id;
        MemberType memberType;
        Nullable!string invitation_id;
        Nullable!string reset_password_id;
        Nullable!DateTime reset_password_time;
        string name;
        @unique @colType("TEXT COLLATE NOCASE") string email;
        string password_hash;
        bool admin;
        bool active;
        bool prospect; // has not yet joined the team; limited to prospect-friendly events, and cannot see other attendees

        static @mapping("person_id") @refersTo!PersonEvent Relation events;
    }

    result.add(createTableSql!(Person_new, true));
    result.add(`INSERT INTO "Person_new" (id, memberType, name, email, password_hash, admin, invitation_id, reset_password_id, reset_password_time, active, prospect) SELECT id, memberType, name, email, password_hash, admin, invitation_id, reset_password_id, reset_password_time, active, prospect FROM "Person"`);
    result.add(`DROP TABLE "Person"`);
    result.add(`ALTER TABLE "Person_new" RENAME TO "Person"`);
    return result;
}

Migration addPersonSlack() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Person ADD COLUMN slack_id TEXT DEFAULT NULL`);
    result.add(`ALTER TABLE Person ADD COLUMN slackNotifications INTEGER NOT NULL DEFAULT 1`);
    return result;
}

Migration addPersonAlertOffset() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Person ADD COLUMN slackEventAlertOffset INTEGER NOT NULL DEFAULT 0`);
    return result;
}

Migration addPersonEventVolunteerAndMessage() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE PersonEvent ADD COLUMN volunteerMinutes INTEGER NOT NULL DEFAULT 0`);
    result.add(`ALTER TABLE PersonEvent ADD COLUMN message TEXT NOT NULL DEFAULT ''`);
    return result;
}

Migration addLocationAdhoc() {
    Migration result;
    result.name = __FUNCTION__;
    result.add(`ALTER TABLE Location ADD COLUMN adhoc INTEGER NOT NULL DEFAULT 0`);
    return result;
}
