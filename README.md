# Daemonscope

A macOS menu bar app for inspecting launchd jobs and Launch Services registrations, and for managing your own launch agents.

It shows which launchd jobs exist on disk, which ones launchd has loaded, whether they're running or disabled, and which apps handle which URL schemes and file types. It can start, stop, load, unload, enable and disable agents in your own login session, and leaves everything else read-only. It never edits or deletes plists.

## Requirements

- macOS 26 or later
- Xcode 26 or later (developed with Xcode 27)

## Build and install

Daemonscope is distributed as source only and signed locally ("Sign to Run Locally"), so it runs only on the Mac that built it.

```sh
xcodebuild -scheme Daemonscope -configuration Release -derivedDataPath build build
ditto build/Build/Products/Release/Daemonscope.app /Applications/Daemonscope.app
open /Applications/Daemonscope.app
```

To update, quit Daemonscope from its menu, rebuild, and copy it over again. It doesn't start at login on its own.

Run the tests with:

```sh
xcodebuild test -scheme Daemonscope -destination 'platform=macOS'
```

## Using it

Daemonscope lives in the menu bar (gear icon) and has no Dock icon. The menu shows counts of third-party jobs by state, a short filterable list, and **Open Daemonscope**, **Refresh** and **Quit**. Closing the main window leaves the app running in the menu bar.

The main window has two sections. Press ⌘F to jump to the search field in either one.

### Launchd

Every job plist found on disk, merged with what launchd reports as loaded:

| State | Meaning |
| --- | --- |
| Running | launchd reports a running process. |
| Loaded, not running | Loaded but idle. Many jobs start on demand, so this isn't necessarily a fault. |
| Disabled | Not loaded, and disabled by launchd's override database or the plist's `Disabled` key. |
| Found on disk | The plist exists, but launchd doesn't report the job loaded in any domain it could load in. |
| Unknown | launchd couldn't be queried, or its answer for this job couldn't be trusted. |

- Plists are read from `~/Library/LaunchAgents`, `/Library/LaunchAgents`, `/Library/LaunchDaemons`, `/System/Library/LaunchAgents`, `/System/Library/LaunchDaemons`, and the `Contents/Library/LaunchAgents` and `LaunchDaemons` folders of apps in `/Applications` and `~/Applications`.
- Loaded state comes from the `system`, `user/<uid>` and `gui/<uid>` domains. Refreshes run every 5 minutes and on demand. All launchctl calls in a refresh share a 30-second budget. If time runs out during individual checks, confirmed results are kept and unchecked candidates appear as Unknown. The menu shows partial-refresh warnings and the number of third-party jobs with unknown state.
- Apple's jobs are hidden by default. A job counts as Apple's only when its plist is under `/System/Library` or `/Library/Apple`, which System Integrity Protection guards; a `com.apple.*` label alone doesn't count, since anyone with admin rights can choose it.
- Per-app instances created for running apps are hidden by default too; the Filter menu shows them.
- Environment variables in plists can hold secrets. They stay hidden until you ask, and are never logged.

### Managing agents

The detail pane's **Manage** section and the table's right-click menu offer actions for agents from `~/Library/LaunchAgents` and `/Library/LaunchAgents` in your own `gui` or `user` domain. These need no admin rights. Every action asks for confirmation first and names the label, plist and program it acts on.

| Action | launchctl | Lasts |
| --- | --- | --- |
| Start | `kickstart` | — |
| Restart | `kickstart -k` | — |
| Stop | `kill SIGTERM` | Until launchd starts it again. A job with KeepAlive usually restarts right away. The loaded settings can differ from the plist on disk. |
| Load | `bootstrap` | Until you log out. |
| Unload | `bootout` | Until your next login. |
| Enable / Disable | `enable` / `disable` | Across reboots. Disabling a loaded job doesn't stop it; unload it too. |

Which actions are offered depends on the job's state. A disabled job offers only Enable, because launchd won't load a disabled job.

Everything else is read-only, and the Manage section says why: Apple's jobs, daemons (they run as root), app-bundled agents (their app registers them; use System Settings → General → Login Items), per-app instances, and any job whose state is Unknown or whose launchd output looked forged.

If the loaded program differs from the one on disk, the confirmation shows both. Before acting, Daemonscope asks launchd about the job again and refuses if its plist or program changed since the last refresh. Before Load, it re-reads the plist and refuses unless it matches what you were shown and only you or root can change it. launchctl is never killed partway through an action: if it takes longer than 60 seconds, Daemonscope reports the result as unknown and refreshes. The Launchd table shows the eventual command result, including the exit status and error text on failure. Further actions stay paused until the command exits and a fresh inventory check succeeds, including the job's own domain and launchd's job details. If the check fails or is incomplete, click Refresh or wait for the scheduled retry. Restarting Daemonscope clears the lock but does not stop a command that is still running. The menu bar stays read-only.

### Launch Services

Apps and the URL schemes and file types they handle, in three views: **Apps**, **URL Schemes** and **File Types**.

This is not the full Launch Services database. Schemes and types are those declared by apps in `/Applications`, `/System/Applications`, `~/Applications` and `/System/Library/CoreServices`. Default and other handlers come from Launch Services itself (NSWorkspace), so they include apps outside those folders, but a scheme or type claimed only by such apps isn't listed. Apps that declare a scheme or type without being registered for it are marked.

## How it gets its data, and its limits

- **Plists** are parsed with `PropertyListSerialization`.
- **Loaded state** comes from `launchctl print <domain>`, with details added from one `launchctl dumpstate`. Neither is a stable API, and both can change between macOS versions.
- **Tamper detection:** launchd prints job labels, arguments and environment values without escaping. A job can therefore try to forge entries in that output. Daemonscope checks the output's structure against counts launchd prints before any job-supplied text. When something looks forged, it asks launchd about the affected jobs one at a time and shows a warning. Treat its results as best-effort with tamper detection, not as proof.
- **Sandbox:** Daemonscope doesn't use the App Sandbox. The sandbox would block reading job folders and running `launchctl`, and App Store distribution is out of scope.
- **False alarms at startup:** a domain that launchd is still setting up, for example right after login, can briefly print a job count that doesn't match its rows. Daemonscope then flags the domain and checks its jobs one by one; the warning clears on the next refresh.
- **Testing status:**
  - Tested on macOS 27 with an administrator account.
  - **Unprivileged access**, approximated by running the data collection as the `nobody` user: the `system` domain was fully readable without admin rights. That covers every job, PID, the disabled list, the dump, and per-job prints. The user's own domain was readable too.
  - **Not tested in a real standard-account session.** `nobody` has no login session, so the `gui` domain and the menu bar UI weren't exercised.
  - macOS 26 hasn't been tested.
