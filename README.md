# Aero — floating personal assistant

A separate, always-on-top desktop app: the DriveSync character floats on
your screen (outside any app window), talks, and shows speech bubbles.

- **Drag** him anywhere. **Tap** to open/close the monitor panel.
  **Double-tap** to repeat the last message.
  **Right-click** (or long-press) for Mute / Quit.
- Starts at the bottom-right of the screen.

## Chat box
Tap the assistant to open his panel, then **type** or tap the **mic** and
speak (`help` lists commands). Ctrl+Alt+Space calls him and starts
listening; while listening he glows blue and shows "Listening…" with the
words he hears.


- On his own: `add Call mom 10 min`, `list`, `done 1`, `pending`,
  `security` (Windows Defender check), `virus scan`, `open drivesync`,
  `time`, `date`, `remind me in 10 min to stretch`,
  `open youtube.com` / `open notepad`, `note buy milk`, `notes`,
  `status`, `mute`, `unmute`, `hide`
- With DriveSync open: `backup`, `maintain` (moves big unused files to
  Drive), `scan`, `storage`, `daily 9pm`, `daily off`

Apps and scripts can send the same commands with
`POST /chat {"text": "..."}`.

## Ask Claude
Aero can ask Claude for answers and plans (Claude never runs anything on
your PC). Get an API key at https://console.anthropic.com (billed
separately from a Claude app subscription), then type in Aero's chat:

```
claude key sk-ant-...
```

The key is stored only on this PC. Then:

- `ask claude <question>`: any question; messages Aero doesn't understand
  also go to Claude
- `plan my list`: Claude estimates minutes for each to-do task and puts
  them in the best order

## Meeting notes (Windows)
When you join a Google Meet, Zoom or Teams call, Aero goes quiet and asks
whether to take notes. He records only after you say yes (or after
`auto notes on`). A red timer shows while he records; click it to stop, or he
stops when you leave. **Always tell the others they are being recorded.**

- `take notes`, `stop notes`, `note <text>` (adds your own line),
  `open meeting notes`, `transcribe last meeting`
- Files go to `Documents\Aero Notes`: the recording (.wav), text (.txt) and
  notes (.md)
- `connect openai` turns the recording into text (the audio is uploaded to
  OpenAI and billed to your key). `connect claude` adds the summary, decisions
  and action items; your own tasks go on the to-do list.

## Google Calendar
Say `connect calendar` and paste your calendar's *Secret address in iCal
format*. It is read-only. Aero lists today's events (`my meetings`), warns you
5 minutes before each one and offers to open its Meet, Zoom or Teams link
(`join meeting`), and names meeting notes after the event. With Claude
connected, today's event names are sent along with your questions.

## Watches the PC and decides (Windows)
Aero sees window names, app names, time per app, battery, memory and disk
space. He does not read what is inside apps. With Claude connected, app names
and time per app are sent along with your questions; window titles are not.

- `apps`, `my day`, `decisions` (what he did on his own), `auto on/off`
- On his own: goes quiet in calls, opens DriveSync if it has been closed for
  10 minutes (once a day), adds your meeting tasks, warns about frozen apps,
  low disk, low battery and long work without a break
- Asks first: recording, moving files. He never closes apps, deletes, sends or
  buys anything.
- `walk on/off`: strolls along the screen now and then

## Pin to the taskbar
Right-click Aero's icon on the taskbar and choose **Pin to taskbar**. Clicking
it later calls him.

## Updates itself
About 20 seconds after starting, and every 6 hours, the assistant checks
the Releases page. When there's a new build he says so, downloads it,
replaces his own files and restarts. Type or say `update` to check now.

## Call him
Press **Ctrl + Alt + Space** anywhere to call the agent (he pops up and
gives a quick status). Press it again, or right-click > Hide, to send him
away. Apps and scripts can also call him with `POST /show` and `POST /hide`.

## Connects to any app
The agent listens on `http://127.0.0.1:47823` (this PC only):

```
POST /say   {"app": "My App", "text": "Hello from my app!"}
GET  /ping  -> ok
POST /status {...}   (DriveSync sends a snapshot every 5 s)
GET  /status         -> {"live": true, "status": {...}}
```

## Monitors DriveSync
While DriveSync is open on the same PC, the monitor panel shows: internet,
Google Drive account and usage, backup running/uploaded/waiting/failed,
daily backup time, last backup, how full each drive is, and your open
to-do tasks. A green dot means DriveSync is connected; red means it isn't
running.

DriveSync sends its announcements here automatically (internet changes,
auto/daily backups, storage alerts). Any other app or script can too, e.g.
PowerShell:

```powershell
Invoke-RestMethod -Method Post -Uri http://127.0.0.1:47823/say `
  -ContentType 'application/json' -Body '{"app":"Script","text":"Done!"}'
```

## Run / build (Windows)
```
cd agent_app
flutter pub get
flutter run -d windows        # or: flutter build windows
```
To start it with Windows, put a shortcut to the built
`aero.exe` in `shell:startup`.
