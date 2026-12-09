# 4H-Alarm Robotics Calendar

A custom-built calendar application for the 4H ALARM Robotics team (FRC 2079). It tracks events, shop days, attendance, and student volunteer hours, and keeps team members informed of events via email and optionally slack.

https://alarmrobotics.com

- [Screenshots](#screenshots)
- [Features](#features)
  - [Main features](#main-features)
  - [Event management](#event-management)
  - [User management](#user-management)
  - [Check-in QR codes](#check-in-qr-codes)
- [Downloading pre-built binaries](#downloading-pre-built-binaries)
- [Building from source](#building-from-source)
- [Running the server](#running-the-server)
- [Configuration](#configuration)
- [Command-line tools](#command-line-tools)
- [Slack integration](#slack-integration)
- [Data, migrations and backups](#data-migrations-and-backups)
- [Development](#development)
- [License](#license)

## Screenshots

**Calendar view.**

![Calendar view](docs/calendar.png)

**Event details.**

![Event details](docs/details.png)

**Team roster.**

![Team roster](docs/roster.png)

## Features

### Main features

- **Event views.** The home page shows events from the start of last month onward, as a month calendar or a list. Filter to "my events" to see only the events you are attending.
- **RSVP.** Mark yourself as attending or declined for any event.  Parent volunteers can also mark when they are going to be present, planning to add ride-share options soon.
- **RSVP messages.** After RSVPing, you can add a message to communicate to the team (e.g. "arriving at 7pm")
- **Check-in.** All participants can check in at the event. A button will appear on the page, or the team can provide a QR code (see [Check-in QR codes](#check-in-qr-codes)) that can be posted at a frequently used location to allow checkins without having to navigate to the app.
- **Notifications.** Email is sent for your RSVP changes, and for changes to events you have marked as attending (see [Notifications](#notifications)).

### Event management

- **Events.** Events can be added, edited, or deleted. Repeating events can be added or edited as a group, including which days per week the event is on.
- **Locations.** Commonly used locations are managed separate from events, and each location can be selected for any event. Ad hoc locations can be added per event when something is a one-off.
- **Attendance requirements.** Events can be setup for maximum and/or minimum attendance levels. Adult attendance requirements can be set. Per 4H rules, at least one mentor must be present at an event when adults are required. The logic as as follows:
    - If minAdults == 0, no adults are required
    - If minAdults &gt; 0, one mentor is required, the rest can be mentors or parents
- **Event types.** All events have a "type", which corresponds to a different color on the calendar for easy identification.
   - shop
   - outreach
   - competition
   - offseason competition
   - recreation
   - fundraising
- **Take attendance.** A mentor can mark students as attending or absent, even on historical events. This helps when students do not have access to the app on their phone, or when a checkin was missed or accidentally added.
- **Volunteer hours.** Any event that counts for volunteer requirements for school can be recorded per student by a mentor. A report of all volunteer hours can be accessed by the student on their profile.

### User management
- **People.** A Person is categorized as a mentor, student, or parent. The type of person determines how they can sign up for events, and figures into the requirements for the event. Administrators can add or edit users, set passwords, deactivate people, or re-send invites.
- **Options.** Users have several options for them:
  - admin: User is an administrator
  - active: User is active (can log in and receive notifications)
  - prospect: People who haven't joined the team yet can be flagged as prospects. They only see events marked as open to prospects, and they can't see who else is attending.
  - slack notifications: User will receive notifications on slack.
- **Profile.** All users can edit their own email, password, and name, and any other options besides administrative options.

### Check-in QR codes

We use QR codes at common locations. The URL on the QR code can trigger checkins by location id, so you don't have to print a new code for each event. When checking in via location, all events for the current day at that location will be checked in.

Use your favorite QR Code generator software, and use the following URL scheme:

```
https://<your host>/checkIn?location_id=<id>&askToConfirm=true
```

where `<id>` is the location's id (shown in the edit link on the Locations page). The "askToConfirm" is optional, but allows you to see the event you are checking into before clicking the button.

TODO: create a QR code generation page on the app.

## Downloading pre-built binaries

Every release is built via github actions. Builds are for Linux x86_64, please reach out if you want something else, I'm sure I can setup more build targets. Each tarball contains the `alarmcal` binary plus the `assets/` directory, which must stay next to the binary.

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

See [Configuration](#configuration) for how to configure the deployment.

## Building from source

Requirements:

- A D compiler and DUB. We recommend and use [LDC](https://github.com/ldc-developers/ldc).
- SQLite development headers (on Debian/Ubuntu: `sudo apt-get install libsqlite3-dev`).

```sh
dub build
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

At startup the server reads `alarmcal_config.json5` ([JSON5](https://json5.org/), so comments and trailing commas are allowed) from the working directory, if it exists.

Example configuration (defaults are shown for optional items):
```json5
{
  email: {
    smtpUrl: "smtps://smtp.example.com:465",
    username: "events@example.com",   // SMTP login; also the From address
    password: "...",
    disabled: false,                  // Optional; true writes emails to .eml files
                                      // instead of sending
  },

  // Drives the daily reminders, weekly digest and Slack alerts.
  notifications: {
    alarmcalSecret: "some-long-random-string",
    periodSeconds: 60,                // Optional; how often the service wakes up to
                                      // check for notifications.
  },

  // Optional; Leave out to disable Slack entirely.
  slack: {
    botToken: "xoxb-...",
    signingSecret: "...",
    eventAlertChannel: "C0123456789", // optional channel for daily shortfall alerts
  },

  timeZone: "US/Eastern",             // the team's time zone.
  host: "https://alarmcal.info",      // public URL used in email and Slack links.
}
```

Note: `notifications.alarmcalSecret` is a shared secret you should set to a random value. The actual value is unimportant, but it must be the same across all workers.

### Scheduled notifications

Notifications are sent out generally at midnight:

- emails everyone attending one of that day's events;
- on Sundays, emails all active students and mentors a digest of the events from Monday through the next Sunday.

Notifications will likely be added as we think of them.

## Command-line tools

Command line tools are included in the binary, but are only used in specific places. Eventually I may add more CLI tools, but for now, the main UI is the web site (except where noted here).

## Slack integration

Slack is optional and is off unless `slack.botToken` is set.

Follow these instructions as a slack administrator on your instance. In the future, we might make this easier to do.

1. Create a Slack app for your workspace and add these bot token scopes: `chat:write`, `im:write`, `users:read`, `users:read.email`.
2. Under **Event Subscriptions**, set the request URL to `https://<your host>/slack/events` and subscribe to the bot events `app_mention` and `message.im`.
3. Install the app, then put the bot token (`xoxb-...`) and the app's signing secret in the `slack` block of the config file.
4. Optionally invite the bot to a channel and set `eventAlertChannel` to that channel's id/name to get alerts from alarmcal.
5. Run `./alarmcal cli slackTest '#your-channel'` to confirm it works.

- **Linking accounts.** Slack members send the bot a DM (or mention it in a channel) with `link` which then links their alarmcal user with their slack user. Emails must be identical in both services for this to work. `unlink` removes the link. After linking, the Slack and calendar email addresses may differ. A linked user receives a DM when they change their RSVP, and when an event they signed up for starts (with a check-in link, unless they have already checked in). Slack notifications can be disabled in your profile on alarmcal.
- **Alert notifications.** Any events that have a shortfall on the day of the event are posted to the notification channel. More alerts and integrations to come later.

## Data, migrations and backups

All data lives in `caldata.sqlite` in the working directory. Back it up like any SQLite database (for example with `sqlite3 caldata.sqlite ".backup backup.sqlite"`).

Schema changes are applied automatically at startup. Before applying migrations, the server copies the database to `migration_backup_<timestamp>_caldata.sqlite` in the same directory. If a migration fails, the backup is restored automatically.

The service will log ANY changes to the database per policy, and will also log errors. Not all accesses are logged (likely going to change), logins are logged. We recommend putting alarmcal in systemd to capture all logs and automatically manage startup.

## Development

```sh
dub build                  # compile
dub run                    # compile and run the server
dub -b unittest            # build and run the unit tests
```

The app is written in [the D programming language](https://dlang.org/) using:

- [serverino](https://github.com/trikko/serverino) for HTTP;
- SQLite via [d2sqlite3](https://github.com/dlang-community/d2sqlite3) and [sqlbuilder](https://github.com/schveiguy/sqlbuilder);
- [diet-ng](https://github.com/rejectedsoftware/diet-ng) templates in `views/`, compiled into the binary;
- [botan](https://github.com/etcimon/botan) for bcrypt password hashing;
- [postino](https://github.com/trikko/postino) for SMTP.

Source code is in `source/alarmcal/`. `CLAUDE.md` describes the architecture in more detail.

### Releases

Releases are created in the GitHub UI with a `vX.Y.Z` tag and release notes. CI builds the tag and attaches `alarmcal.tar.gz` to the release. Every push to `master` updates the rolling `dev` prerelease. The version and release notes of the running build appear in the app's About popup.

## License

[Boost Software License 1.0](/LICENSE.txt).
