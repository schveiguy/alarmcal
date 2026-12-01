# 4H-Alarm Robotics Calendar

A custom-built calendar application for the 4H ALARM Robotics team (FRC 2079). It tracks events, shop days, RSVPs, attendance, and student volunteer hours, and sends reminders by email and Slack.

https://alarmrobotics.com

- [Features](#features)
- [Downloading a build](#downloading-a-build)
- [Building from source](#building-from-source)
- [Running the server](#running-the-server)
- [Configuration](#configuration)
- [Command-line tools](#command-line-tools)
- [Slack integration](#slack-integration)
- [Data, migrations and backups](#data-migrations-and-backups)
- [Development](#development)
- [License](#license)

## Features

### For everyone

- **Calendar and list views.** The home page shows events from the start of last month onward, as a month calendar or a list. Filter to "my events" to see only the events you are attending. The page refreshes itself in the background so RSVP counts stay current.
- **RSVP.** Mark yourself as attending or declined for any event. Each event shows how many students, parents and mentors are going, and whether it meets its minimums (students, adults, and at least one mentor when adults are required). Students cannot sign up once an event reaches its student cap.
- **RSVP messages.** Attach a short note (up to 50 characters) to your RSVP, such as "leaving at 7".
- **Check-in.** At an event, check in to record attendance, either with the Check In button, the link in the reminder email, or by scanning a location's QR code (see [Check-in QR codes](#check-in-qr-codes)). Once you have checked in you can no longer cancel your RSVP.
- **Notifications.** You get an email when you sign up for or decline an event, when an event you're attending is changed or removed, and on the morning of each event you're attending. Students and mentors also get a weekly digest every Sunday covering the coming week. If you link your Slack account, RSVP confirmations also arrive as Slack DMs (this can be turned off in Edit Profile).
- **Profile.** Change your name, email, password, and Slack notification preference. Changing your password signs out your other sessions.
- **Forgot password.** Request a reset link from the login page. The link is valid for 20 minutes.

### For mentors

- **Take attendance.** Once a mentor has checked in to an event that has started, they can check students in or out of it.
- **Volunteer hours.** For any event that has started, mentors can record how many minutes each checked-in student volunteered. Students can view their own hours under "My Volunteer Hours"; mentors and admins can view any student's.

### For administrators

- **Events.** Add, edit and delete events. An event has a title, type (shop, outreach, competition, off-season competition, recreation, fundraising), date and time, location, student minimum/maximum, adult minimum, and whether prospects may attend.
- **Repeating events.** When adding an event, choose days of the week and an end date (up to one year out) to create a weekly series. When editing or deleting, choose to apply the change to this event only or to this and all later events in the series.
- **Locations.** Manage named locations with a street address or an `http(s)://` meeting URL. Addresses link to Google Maps; URLs link straight to the meeting. For one-off places, pick "Ad hoc" on the event form and type an address instead of creating a named location.
- **People.** Add members as students, parents or mentors, and mark them as admin, active, or prospect. Either set a password directly or send an email invitation, which lets the person choose their own password (they cannot log in until they accept it). Inactive members cannot log in. Admins can bulk-edit several people or locations at once.
- **Prospects.** People who haven't joined the team yet can be flagged as prospects. They only see events marked as open to prospects, and they can't see who else is attending.
- **Event changes notify attendees.** Editing or deleting an event emails everyone who is attending it.

### Check-in QR codes

Every location can have a printed QR code at the venue. Point it at:

```
https://<your host>/checkIn?location_id=<id>&askToConfirm=true
```

where `<id>` is the location's id (shown in the edit link on the Locations page). Scanning it checks the person in to every event they are attending at that location today, after a confirmation page. Leaving `askToConfirm=true` in the URL keeps a stray scan from checking someone in by accident.

## Downloading a build

Builds are for Linux x86_64. Each tarball contains the `alarmcal` binary plus an `assets/` directory, which must stay next to the binary.

- **Latest release:**

  ```sh
  curl -L -o alarmcal.tar.gz https://github.com/schveiguy/alarmcal/releases/latest/download/alarmcal.tar.gz
  ```

- **A specific release** (replace `v1.0.0` with the version you want; see the [releases page](https://github.com/schveiguy/alarmcal/releases)):

  ```sh
  curl -L -o alarmcal.tar.gz https://github.com/schveiguy/alarmcal/releases/download/v1.0.0/alarmcal.tar.gz
  ```

- **Development build** (latest `master`, may be unstable):

  ```sh
  curl -L -o alarmcal.tar.gz https://github.com/schveiguy/alarmcal/releases/download/dev/alarmcal.tar.gz
  ```

Then extract it:

```sh
tar xzf alarmcal.tar.gz
```

The runtime needs the SQLite shared library (`libsqlite3`) and libcurl installed.

## Building from source

Requirements:

- A D compiler and DUB. CI uses [LDC](https://github.com/ldc-developers/ldc) 1.43.0.
- SQLite development headers (on Debian/Ubuntu: `sudo apt-get install libsqlite3-dev`).

```sh
dub build --compiler=ldc2
```

This produces the `alarmcal` binary in the repository root. HTML templates are compiled into the binary; the `assets/` directory is not, so ship it alongside the binary.

## Running the server

Run the binary from the directory that holds `assets/` and (optionally) the config file:

```sh
./alarmcal
```

The server listens on `http://127.0.0.1:8080`. It is meant to sit behind a reverse proxy (nginx, Caddy, etc.) that terminates HTTPS. The proxy should set the `X-Forwarded-Proto: https` header, so the session cookie is marked `Secure`.

On first start, the server creates the SQLite database `caldata.sqlite` in the working directory. Then add the first administrator from the command line:

```sh
./alarmcal cli addUser "Jane Doe" jane@example.com 'a-good-password' mentor admin
```

Log in as that user to add everyone else through the web interface.

## Configuration

At startup the server reads `alarmcal_config.json5` ([JSON5](https://json5.org/), so comments and trailing commas are fine) from the working directory, if it exists.

```json5
{
  // Required when the config file is present.
  email: {
    smtpUrl: "smtps://smtp.example.com:465",
    username: "events@example.com",   // SMTP login; also the From address
    password: "...",
    disabled: false,                  // optional: true writes emails to .eml files instead of sending
  },

  // Optional. Drives the daily reminders, weekly digest and Slack alerts.
  notifications: {
    alarmcalSecret: "some-long-random-string",
    periodSeconds: 60,                // how often the server checks for a new day
  },

  // Optional. Leave out to disable Slack entirely.
  slack: {
    botToken: "xoxb-...",
    signingSecret: "...",
    eventAlertChannel: "C0123456789", // optional channel for daily shortfall alerts
  },

  timeZone: "US/Eastern",             // optional; the team's time zone
  host: "https://alarmcal.info",      // optional; public URL used in email and Slack links
}
```

| Setting | Description |
|---|---|
| `email.smtpUrl` | SMTP server URL. |
| `email.username` / `email.password` | SMTP credentials. The username is also used as the sender address ("Alarm Events"). |
| `email.disabled` | When `true`, no mail is sent; each message is saved as `email_<timestamp>.eml` in the working directory. Useful for testing. |
| `notifications.alarmcalSecret` | Shared secret for the server's internal `/poke` timer request. Set this to a random value; it guards an endpoint that is not behind login. |
| `notifications.periodSeconds` | Timer period in seconds (default 60). |
| `slack.*` | See [Slack integration](#slack-integration). |
| `timeZone` | Time zone (IANA name) used for "today", check-in, and reminder timing. Default `US/Eastern`. |
| `host` | Base URL that links in email and Slack messages point to. Default `https://alarmcal.info`. |

### Scheduled notifications

Once a minute (by default), the server checks whether the date has changed in the configured time zone. At the start of each day it:

- emails everyone attending one of that day's events;
- posts a Slack alert to `eventAlertChannel` for each of that day's events that doesn't meet its minimums, listing how many more students, adults or mentors are needed;
- on Sundays, emails all active students and mentors a digest of the events from Monday through the next Sunday.

The first check after the server starts only records the current time, so restarting the server during the day does not resend that morning's emails.

## Command-line tools

```sh
./alarmcal cli addUser <name> <email> <password> <membertype> [admin]
```

Adds a person. `<membertype>` is `student`, `parent` or `mentor`; add the literal word `admin` to make them an administrator.

```sh
./alarmcal cli slackTest [email|#channel|id]
```

Checks the Slack bot token and prints the bot user and workspace. With an argument it also sends a test message: to a person (looked up by email), a channel (by `#name`), or a raw Slack channel or user id.

## Slack integration

Slack is optional and is off unless `slack.botToken` is set.

1. Create a Slack app for your workspace and add these bot token scopes: `chat:write`, `im:write`, `users:read`, `users:read.email`.
2. Under **Event Subscriptions**, set the request URL to `https://<your host>/slack/events` and subscribe to the bot events `app_mention` and `message.im`.
3. Install the app, then put the bot token (`xoxb-...`) and the app's signing secret in the `slack` block of the config file.
4. Optionally invite the bot to a channel and set `eventAlertChannel` to that channel's id to get daily alerts about understaffed events.
5. Run `./alarmcal cli slackTest '#your-channel'` to confirm it works.

Requests to `/slack/events` are not behind login. Instead, each one must carry a valid Slack request signature from the last 5 minutes.

**Linking accounts.** Members send the bot a DM (or mention it in a channel) with `link`. The bot looks up their Slack email; if it matches an active calendar account, the two accounts are linked and the member starts getting RSVP notifications by DM. `unlink` removes the link. After linking, the Slack and calendar email addresses may differ.

## Data, migrations and backups

All data lives in `caldata.sqlite` in the working directory. Back it up like any SQLite database (for example with `sqlite3 caldata.sqlite ".backup backup.sqlite"`).

Schema changes are applied automatically at startup. Before applying any new migration, the server copies the database to `migration_backup_<timestamp>_caldata.sqlite` in the same directory. You can delete old backups once you've confirmed an upgrade works.

## Development

```sh
dub build                  # compile
dub run                    # compile and run the server
dub -b unittest            # build and run the unit tests
```

The app is written in [D](https://dlang.org/) using:

- [serverino](https://github.com/trikko/serverino) for HTTP;
- SQLite via [d2sqlite3](https://github.com/dlang-community/d2sqlite3) and [sqlbuilder](https://github.com/schveiguy/sqlbuilder);
- [diet-ng](https://github.com/rejectedsoftware/diet-ng) templates in `views/`, compiled into the binary;
- [botan](https://github.com/etcimon/botan) for bcrypt password hashing;
- [postino](https://github.com/trikko/postino) for SMTP.

Source code is in `source/alarmcal/`. `CLAUDE.md` describes the architecture in more detail.

### Releases

Releases are created in the GitHub UI with a `vX.Y.Z` tag and release notes. CI builds the tag and attaches `alarmcal.tar.gz` to the release. Every push to `master` updates the rolling `dev` prerelease. The version and release notes of the running build appear in the app's About popup.

## License

[Boost Software License 1.0](https://www.boost.org/LICENSE_1_0.txt).
