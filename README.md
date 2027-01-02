# Waytrace

An iPhone app that records everywhere you go: press **RECORD**, put the phone
away, press **STOP** when you're done (or leave it running for days). It
replaces two workflows:

- **Photo EXIF → KML.** Every point has what a photo's GPS EXIF has (time,
  position, accuracy, altitude, speed, direction of travel), with no photos to
  take. Export → **KML** gives the same line-plus-point-markers file, with
  the photos you took during the recording as points on the line. The
  **Photos** tab does what exif2kml.py did: every photo on a map, and a KML
  line through them for any day or range of days.
- **Google Timeline → `road_to_kml.py`.** road_to_kml.py is built into the app
  (the **Roads** tab, and **Map roads traveled** on any recording), so the road
  surfaces come out as KML on the phone. Export → **Records.json** still works
  with the Python script on a computer. A recording has a point every 10 s
  instead of Timeline's one a minute, plus each point's real accuracy and
  travel mode.

Targets iOS 17 and later, so it runs on an iPhone 11 (which runs iOS 26 and 27).

---

## Build and install

**No Mac?** Follow [INSTALL_WITHOUT_MAC.md](INSTALL_WITHOUT_MAC.md). GitHub
builds the app on a cloud Mac, and Sideloadly installs it from a Windows PC.

**With a Mac (Xcode 26 or later):**

1. Unzip, then double-click **`Waytrace.xcodeproj`**.
2. Select the **Waytrace** target → **Signing & Capabilities**:
   - **Team:** your Apple ID. A free account works; add it under Xcode ›
     Settings › Accounts.
   - **Bundle Identifier:** change `com.example.waytrace` to something unique,
     e.g. `com.yourname.waytrace`.
   - Do the same for the **WaytraceControls** target (the Control Center
     buttons): same Team, and the app's ID plus `.controls`
     (`com.yourname.waytrace.controls`).
3. Plug in the iPhone and pick it as the run destination. If asked, turn on
   **Developer Mode** on the phone (Settings › Privacy & Security › Developer
   Mode) and restart it.
4. Press **Run** (⌘R). The first time, the phone may ask you to trust the
   developer under Settings › General › VPN & Device Management.

With a free Apple ID, the app stops opening after **7 days**; press Run again
to reinstall it (your recordings are kept). A paid developer account
($99/year) makes an install last a year.

**If the project won't open:** install XcodeGen (`brew install xcodegen`),
delete `Waytrace.xcodeproj`, and run `xcodegen` in this folder.
Alternatively, create a new iOS App project (SwiftUI) named Waytrace and
delete its template Swift files. Then drag in the `Waytrace` folder and set
the build settings **Info.plist File** = `Waytrace/Info.plist`, **Generate
Info.plist File** = No, **iOS Deployment Target** = 17.0, **Swift Language
Version** = 5, and **Default Actor Isolation** = nonisolated. That
leaves out the Control Center buttons; for them, add a Widget Extension
target named WaytraceControls (iOS 18) holding `WaytraceControls/` and
`Waytrace/Intents/RecordingIntents.swift`.

---

## First run

1. Press **RECORD** and allow location access.
2. When asked again, choose **Change to Always Allow**. Recording works with
   "While Using", but "Always" lets iOS restart the app and continue the
   recording if it ever gets closed in the background.
3. Keep **Precise Location** on.
4. At the first **STOP**, allow **Motion & Fitness**. That lets each point be
   labelled walking, running, cycling, driving or stationary.

A blue location indicator shows in the status bar while recording. Don't
swipe the app away in the app switcher, since that ends the recording until
you open it again (a notification says so). After a phone restart, Waytrace
picks the recording up again in the same file as soon as iOS starts it, usually
once you've unlocked the phone and moved a little way (with location access on
"Always"). Opening the app does it at once.

---

## How points are chosen

| Rule | Default |
|---|---|
| One save attempt every | 10 s |
| Skip if within this distance of the **last saved** point | 10 m |
| Skip if accuracy is worse than | ±50 m |
| Drift guard: also skip unless the move exceeds the fix's own accuracy | on |
| New file at local midnight | on |

All of these are in Settings (gear icon, top left) and apply at the next RECORD. (The defaults
used to be 15 s and 20 m; a phone still on exactly those moves to the new ones
once, and any other value you chose is kept.)

- **Background.** iOS doesn't allow true background daemons. Instead, the app
  uses the background-location mode, which keeps it alive only while
  location updates run.
- **Why it's lightweight.** Core Location has a 5 m distance filter, so while
  you're still the app isn't woken at all. While you move it gets about one
  fix a second and does a single comparison per fix.
- **The save attempt.** Each attempt uses the newest fix, or a fix from the
  previous 3 s if that one is more accurate. Saving appends one ~150-byte line
  to a CSV.
- **Battery: the GPS rests while you stay put.** The GPS is the main battery
  cost, so after you've been still for 4 minutes it is turned down to cell-tower
  accuracy until you move (Settings › Battery; on by default). It only rests
  when every sign agrees: no fix leaves a small circle (40 m, more for vague
  indoor fixes), the motion sensor reports no walking, cycling or driving, and
  fewer than 30 steps are counted. Sitting at a red light or in a traffic jam
  reads as driving, and a short break on a hike is shorter than 4 minutes, so
  neither rests. If you wake it but never leave the spot, 2 minutes are enough.
  Location updates never stop, so the app stays alive exactly as before and the
  recording carries on. It wakes after about 10 steps, as soon
  as the phone senses walking or driving, when you leave a 150 m geofence (with
  "Always" access), or at a quick GPS check every 5 minutes; the status card
  shows when it rested and what woke it. Nothing is saved while resting, since
  you haven't gone anywhere. The app's own upkeep (noting that it's running, the
  battery level, whether a backup is due) comes every 30 seconds then, not 15.
- **Battery: no searching without a signal.** On a plane, in a tunnel or on the
  Metro the GPS would search all the time, which costs as much as recording.
  After 2 minutes without a position good enough to save, it looks for 15 seconds
  every minute instead (30 seconds every fifth time, as a GPS that was off for
  long can need more), and at once when you set off walking or driving. In
  simulations the track picks up about 20 seconds after the signal returns, 1
  minute at most, or up to 5 minutes if the GPS needs more than 15 seconds to
  find itself. A long red light isn't taken for a lost signal: iOS sends no
  positions while you stand, so Waytrace first asks for one.
- **Turns.** Between attempts, a turn of **60° or more** in your direction of
  travel since the last saved point saves a point straight away, so corners
  stay sharp instead of being cut (at 10 s and 30 mph a corner could be cut by
  up to about 130 m). It reads the GPS's own direction of travel, and only
  when it's reliable: moving faster than 1 m/s with the direction known to
  ±30°. It costs no battery, since fixes already arrive about once a second
  while you move and this only looks at each one's direction. The distance,
  accuracy and drift rules still apply to a turn point. The Record screen
  counts them ("at turns").
- **No road snapping.** The activity type is `.other`, so a walk across a
  plaza or field is recorded as walked.
- **Drift guard.** Indoors, wifi positions (±30–65 m) wander 20–50 m while
  you sit still. In testing, the guard removed about half of that drift; the
  motion labels catch the rest (see KML below). Outdoors, with ±3–10 m GPS,
  the distance rule (10 m by default) applies exactly. Turn it off in Settings
  to use only the distance rule.
- **Interruptions.** If recording is interrupted (app killed, phone off), it
  resumes in the same file with a new *segment* number. Exports break the
  line there instead of drawing a straight jump across the gap.

Your files are in the **Files** app under On My iPhone › Waytrace:
`Tracks/` holds the recordings and `Exports/` the latest exports.

**The Recordings list** shows each recording's start, how long it ran, how far
it went and its file size (worked out in the background the first time the
list shows it). Swipe a recording right to export it, or left to delete it;
the question about deleting appears beside that recording. The recording in
progress can't be deleted, and its own screen updates as points come in. RECORD
and STOP give a tap you can feel.

---

## Exports

Open a recording and tap **Export…** (or swipe it right in the list), or use
**Export all** (top left) for every recording combined.

| Format | Use it for |
|---|---|
| **KML** | Google Earth / My Maps. A red line, plus a marker per point; tap one to see its time, accuracy, altitude, speed, course and activity. There are no points from while you stayed put (labelled *stationary*, usually indoor drift): the times of the points before and after show it. A pause at a red light keeps its point, and so does one labelled *stationary* while you were plainly moving (phones do that on planes). If you never moved, only the first and last point are there. Every photo and video taken during the recording (screenshots left out) is a point too, named by its file (`IMG_1234`), and a vertex of the line, slotted in by the time it was taken. A photo with its own location sits there; one without (yellow camera) is placed on the recording by time. Only the recording's own time span is searched (plus 5 minutes either side), so nothing from before you had the app is added. |
| **Records.json** | `road_to_kml.py --track`. Google Takeout's Records.json format, which `road_tracks.py` already reads, with per-point accuracy and travel mode. |
| **GPX** | Any GPS tool, and `exiftool -geotag` if you ever want to geotag photos from the track. Accuracy, speed and course are in `<extensions>`. |
| **CSV** | The raw recording, one row per point. |

### Using the Records.json with road_to_kml.py

```
python road_to_kml.py --track 2026-11-06_08-12-03_Records.json --date 2026-11-06
python road_to_kml.py --track waytrace_all_Records.json --date 2026-11 --travel-modes walk
```

How `road_tracks.py` treats this file:

- **Accuracy.** Each point's real accuracy sets how far the matcher looks for
  a road. A ±5 m GPS point uses the 8 m minimum instead of the 35 m assumed for
  Timeline path points, so parallel streets and plaza paths are told apart
  better.
- **Accuracy cutoff.** Points less accurate than ±40 m are dropped by the
  script (its `raw_max_acc`).
- **Travel modes.** automotive → `IN_VEHICLE` (drive), walking/running →
  `WALKING`/`RUNNING` (walk), cycling → `ON_BICYCLE` (bike). Train rides are
  found with the map (see Roads below).
- **Stationary points.** These become `STILL`, which the script drops. A short
  stop *between* two points of the same mode (a crosswalk, a red light) takes
  that mode instead, so the trip isn't split there.
- **Unlabelled points.** Points with no motion label have no mode and count as
  "other" unless a neighbouring point sets one.
- **Times.** Times are written with your UTC offset (`-05:00`), so `--date`
  picks days as you lived them.

Each point looks like this (`velocity` m/s, `heading` degrees true; the
`confidence` of 100 is a placeholder, since Core Motion's own confidence
isn't stored):

```json
{
  "accuracy": 4.7,
  "activity": [{"activity": [{"confidence": 100, "type": "WALKING"}],
                "timestamp": "2026-11-06T08:12:45.120-05:00"}],
  "altitude": 52.3, "heading": 271.0, "headingAccuracy": 12.0,
  "latitudeE7": 389123456, "longitudeE7": -770456789,
  "timestamp": "2026-11-06T08:12:45.120-05:00",
  "velocity": 1.42, "velocityAccuracy": 0.3, "verticalAccuracy": 3.9
}
```

### Things to know

- **Direction is direction of travel** (GPS course), the same as EXIF
  `GPSDestBearing`. A pocketed phone can't give a meaningful equivalent of EXIF
  `GPSImgDirection` (where the camera pointed), so that isn't recorded.
- **Core Motion's "automotive" includes buses and trains.** Exported files say
  driving for both. Road to KML finds the train rides with the map and draws
  them on their tracks (see Roads below).
- **Motion labels are filled in when you press STOP** (and at midnight for
  day-split files) from the iPhone's own motion history. That history only
  goes back 7 days. If a recording missed its labels, open it and tap **Fill
  in walking / driving labels** within the week.

## Daily road map

Each time you press **STOP**, that recording is run through Road to KML with
the **GPS history** settings from the Roads tab, into its own file named after
the recording: `Road KML/roads_YYYY-MM-DD_HH-MM-SS.kml` (recording
`2026-11-08_09-12-44.csv` gives `roads_2026-11-08_09-12-44.kml`). Two
recordings on one day give two files. A recording that runs past midnight
without "Start a new file each day" gives one file per day; the later part is
named for that day from midnight (`roads_2026-11-09_00-00-00.kml`).

A file name is never reused, so one map can never overwrite another: before a
run, Waytrace checks the Road KML folder on the phone, the backup folder (even
for files you've since cleared from the phone, and files iCloud keeps only in
the cloud), and the other maps waiting to run. If the name is taken, `_2`,
`_3`… is added. There's deliberately no running "everywhere" map; that stays
in your QGIS workflow. A recording that runs past midnight maps the
finished day the next time you open the app (heavy work never runs in the
background alongside a recording, except the reruns below). Turn it off in
Settings › Daily road map.

**When the map servers are busy**, a map that failed, or was saved with some map
data missing, is tried again until it's complete: after 30 minutes, 2 hours and
6 hours, then once a day (for about a month). A more complete map takes the
place of that map's own incomplete one, here and in the backup: the only case
where a file is replaced. You get a notification for the first try and when it's
complete, not for the tries in between. A run that fails for a reason of its own
is tried three times.

**After an update**, the first time you open Waytrace it asks whether to rerun
the road maps from before it (being re-signed with the same build isn't an
update). It covers every recording that has a road map: those on the phone, and
those whose KML is only in the backup. Each whole recording gets one new map
beside the old one (`_2`). They're done one at a time, newest first, with today's
GPS history settings, only on Wi-Fi (each one downloads its maps again), while
Waytrace is open. While a recording is going in the background, they go on when
the phone is charging and the GPS is resting. One notification comes when all are
done. Settings › Daily road map shows how many are left and can stop them, or
start them at any other time (**Rerun earlier road maps…**). Maps made from
other files (a Google Timeline, a named road) aren't rerun.

The road map has no photo markers: the photos go on the recording's own line
KML (see Backup below). With **Use my photos** on (Roads › GPS history, on by default), the photos also
help find the roads: each one with a location, taken during a trip, is one more
point of that trip for the map matching, if it fits where the trip went at the
time (see Roads below).

With **Find my flights** on (Roads › GPS history, on by default), a flight you
took that day is saved as its own KML too, beside the road map (see Roads
below). A flight that lands after midnight, or that began in the recording
before, is saved with the recording it landed in.

A run keeps going when you switch to another app: while it works, location
updates at cell-tower accuracy (no GPS) keep Waytrace running, and the engine
paces itself in the background so iOS doesn't stop it for using too much CPU.
A notification comes when a run finishes, saying if anything went wrong
(failed rows, trips that couldn't be matched, gaps, map data that couldn't be
downloaded). Manual runs only notify if you've left the app.

The logs of the last 200 runs are kept in `Road KML/Logs` on the phone, and
listed in the Roads tab: the list button (top left), then **Earlier runs**. A run
that was cut off, as iOS closed Waytrace, is there too and says so.

## Backup to iCloud Drive

Settings › Backup › **Choose a folder in iCloud Drive…** (make one first, e.g.
iCloud Drive › Waytrace). Only KML files are copied: each recording's KML into
`Recordings/` and the road maps into `Road KML/`, at STOP (once the recording's
KML is written), after each Road to KML run, and with **Back up now**. A
recording's CSV and log stay on the phone. Only changed
files are copied, and nothing is ever deleted from the backup (CSV and log
files copied by earlier versions stay there until you delete them in Files).

If backups have been failing for a day, a notification says so: files that can't
be copied, or that iCloud hasn't taken a day after they were copied (often
because iCloud storage is full). If Waytrace can't get to the folder at all, it
says so at once. It says it again every three days while it lasts.

A recording's KML (`2026-11-08_09-12-44.kml`) is the same file as Export › KML:
the line, a marker for every point (with its time, accuracy, altitude, speed,
direction and activity) except the ones from while you stayed put, and the
photos and videos taken during the recording as points on the line. It's made
when you press STOP (or at midnight, with "Start a new file each day"), once
the walking/driving labels are filled in, and made again if you fill the
labels in later. **Back up now** also makes one for any finished recording
that doesn't have one, or whose KML is older than the recording.

**Check for photos again**, on a finished recording's page, is for photos that
reach your library later, from a camera or someone else's phone, say. It looks
for photos and videos taken during the recording, adds the new ones to the KML,
updates the ones whose place or time you've changed, and backs the KML up again.
If some of the KML's photos aren't in your library any more, it asks whether to
keep them. A KML from an earlier version of the app is brought up to date at the
same time. It only runs when you press it, and the road map stays as it is. It
needs the recording itself, so not one deleted from the phone.

**Photos taken during a gap** (with another phone while yours was off, say) stay on
one line: the red line breaks at the longest stretch without a point or a photo.

**The recording in progress** is copied too, as a KML of what it has so far:
every 30 minutes while you're on the move, 10 minutes or more after the last
copy once the GPS is resting (you've stopped somewhere), soon after Waytrace
picks up again from an interruption, and with **Back up now**. Nothing is
copied while no points are being added, so a night at home uploads nothing. The
file has the recording's usual name, and its title inside says "in progress, up
to" the time of its last point; the finished KML replaces it at STOP. It's a
normal recording KML, so if it's all you have left, `--recordings` reads it. It
never counts as the finished one, so it can't make a recording eligible for
**Delete backed-up recordings**. A KML is about 1 KB per point (some 400 KB for
an hour on the move) and is copied whole each time, which is why it isn't done
more often.

**Delete backed-up recordings…** (Settings › Backup) frees space on the phone.
It deletes only recordings that ended **7 or more days ago** and whose KML is
confirmed in `Recordings/`: present, the same size as on the phone, and
uploaded by iCloud (files iCloud keeps only in the cloud count as uploaded).
The recording's CSV, KML and log are then gone from the phone, and its KML in
the backup is what's kept. A recording with no KML, or whose KML is older than
the recording, is never deleted. It lists how many it will delete and asks
first; a recording in progress is never touched. Older recordings whose KML
isn't in the backup yet are counted, so you can press **Back up now** and try
again. **Stop backing up** asks first; what's already in the folder stays
there.

## If a recording stops by itself

Notifications come when something ends or blocks a recording, so there's no need
to look in on it:

- **Waytrace stopped running** (iOS closed it, it crashed, Sideloadly re-signed
  it): about 20 minutes later, or an hour if the GPS was resting. While it
  records, a warning is always waiting with iOS, and Waytrace keeps putting it
  off; once it's gone, nothing does. iOS may also hold an app for a while without
  closing it, mostly during a rest. So that this doesn't set it off, the warning
  during a rest comes after 12 hours until Waytrace has run through a whole hour
  of resting on this phone.
- **You swiped it away** in the app switcher: straight away.
- **Points can't be saved** (the storage is full, say), **Precise Location** was
  turned off, or **location access** was, which ends the recording.

After a restart, iOS may start Waytrace before the phone is first unlocked, when
an app's files and settings are still locked. It then waits for the unlock and
picks up the recording. While it isn't recording but should be, it tries again
every time iOS gives it a location.

## Gaps, battery and the battery saver log

If Waytrace stops while recording (the phone was off, iOS closed it, a Sideloadly
refresh restarted it…), the recording picks up again when it can. The gap is
noted in the recording's log (`<name>.log.json` next to the CSV): when, how long,
the likely cause, and how far you moved meanwhile. The recording's page lists
the gaps, exported KML shows each as a yellow line between the points either
side (a line only, no point), and a gap of 10 minutes or more sends a notification when recording
resumes.

The same log keeps each GPS rest and what woke it. The recording's page sums
them up and flags any wake where only the 5-minute GPS check noticed you'd
left (the one case where a little track before it could be missing).

It also keeps the **battery level**: when recording starts and stops, at each
GPS rest and wake, at midnight, and whenever the level changes (iOS reports it
in 1% steps). The recording's page charts it, with the GPS rests shaded, and
lists the percentage used, the rate per hour, the rate with the GPS on and
with it resting, time on the charger (left out of the rates) and whether Low
Power Mode was on. The level counts everything else the phone did too, so
short stretches are rough; over a day it shows what recording costs and what
resting saves. Recordings made before this have no battery section.

## Photos

The **Photos** tab is exif2kml.py on the phone. It shows every photo and video
in your library that has a location (screenshots left out) on a map, grouped
into numbered clusters where they're dense; tap a cluster to zoom in, or a
photo for its file name, time and a small picture.

Choose **Day**, **Range** (first and last day) or **All**, and the map shows
just those; the line under it says how many there are, of how many in all. Day
starts on today, or on the last day with a photo if today has none yet. **Make KML line** writes a red line through them in the order
they were taken, with a pin for each one named by its file (`IMG_1234`) and
holding its time and altitude; turn off **Photo markers in the KML** for the
line alone. The file goes to `Exports/` as `photos_2026-11-08.kml`,
`photos_2026-11-01_to_2026-11-08.kml` or `photos_all.kml`, and **Share** sends
it anywhere. Photos without a location are counted but can't be shown or
drawn. With limited photo access (iOS's "Selected Photos"), only the photos
you've shared with Waytrace are there.

## Control Center and Shortcuts

On iOS 18 and later, Waytrace adds two Control Center buttons, **Start
recording** and **Stop recording**: open Control Center, tap **+** (top left)
› **Add a Control**, search for Waytrace, and place them. The same two actions
are in the Shortcuts app and Siri ("Start recording in Waytrace"), and can go
on the Action button, Back Tap or an automation.

Either one opens Waytrace on the Record screen, because iOS only lets an app
that's on screen start the GPS. Start begins recording just like RECORD
(nothing changes if it's already recording). Stop asks first, the same as
STOP; if nothing is recording, it says so.

## Signing reminder

A free Apple ID signs the app for 7 days. Settings shows when this install
expires. Notifications come 24 hours before and again 3 hours before, and the
Record screen shows a banner in the last 24 hours. When a refresh renews the
app, Settings shows when, and if it happened in the background a notification
says so. Set up Sideloadly's
automatic refresh ([INSTALL_WITHOUT_MAC.md](INSTALL_WITHOUT_MAC.md), part D) and
your PC re-signs it over Wi-Fi before then. Reinstalling over the app keeps
your recordings; deleting it erases them (another reason for the backup).

## Roads (road_to_kml.py in the app)

The **Roads** tab is road_to_kml.py and its browser interface, ported to Swift
(the `RoadKit` package). Everything the script does runs on the phone: OSM
(Overpass, with the same mirror list, retries and mirror tally), TIGER/Line
county downloads including alternate names, aliases, intersection fill and
trimming, ramps, pavement outlines, `--from`/`--to` stretches, GPS-history map
matching. It needs a network connection for the map data.

- **GPS history**, **Flight** and **Road** are the same forms, in the same order, as the browser
  UI, with the same options. **Road** finds a road by its name, or as one OpenStreetMap way from
  a link or a file (**Find the road by**). The pin buttons pick a `--from`/`--to` point on a map.
  The data sources say "Needs counties" only while a state you entered is missing one.
- Running a list of roads from a CSV (`--batch`) is for road_to_kml.py on a computer. It was a
  tab here too, until it was taken out as never used.
- **GPS history** takes Waytrace recordings (**Add a recording**) and any file
  the script reads: Timeline.json / location-history.json, Takeout
  Records.json and Semantic Location History, GPX, KML, GeoJSON.
- **Use my photos** (GPS history › Photos, on by default) gives the run your
  photos and videos from those dates (`--photos`). Just before the run,
  Waytrace writes their names, times and places from the library to
  `Inputs/photos_<dates>.csv`. A photo with a location, taken during a trip,
  becomes one more point of that trip, so the roads between Timeline's sparse
  points are found more reliably. Timeline stamps its points only to the
  minute while a photo's time is exact, so a photo goes between the two points,
  among those its time allows, where it adds the least distance to the way;
  that keeps the trip from seeming to double back. A photo is only used if
  getting to it and back on course was possible in the time between those
  points and it doesn't lie behind the one before or past the one after;
  photos taken while you were stopped aren't used. The log counts what was
  used and left out. On a computer, road_to_kml.py reads photo folders instead
  (`--photos "D:\Pictures\iPhone"`).
- **Use my recordings** (GPS history › Recordings, on by default) gives the run
  this phone's Waytrace recordings from those dates (`--recordings ../Tracks`).
  Where a recording covers the time (with breaks of up to 10 minutes, plus a
  minute either side), its points are used and the other files' points for
  that time (such as a Timeline's) are left out, for the roads and on the
  line; the rest of the day comes from the other files. Timeline's activities
  still say which trips were drives or walks. The log says how many recordings
  were used and how many points they replaced. It's off for the daily road map
  and **Map roads traveled**, which map a recording on its own. On a computer,
  point road_to_kml.py at the backup's Recordings folder
  (`--recordings "D:\iCloudDrive\Waytrace\Recordings"`); it reads the
  recordings' KMLs there (or a CSV, where one has the same name).
- **Also save the line** (GPS history › Line) also saves every point of those
  dates as a line KML in the layout of a recording's KML, with every photo as
  a camera marker and a vertex, in the gap where it fits best (as above), so
  the line doesn't zig-zag back to it: `track_2026-10-30_line.kml`
  (`--line`). **Line only** makes just that file, with no map downloads.
  Stops are included, as in a recording; the line breaks where 30 minutes or
  more passed and you moved over 1 km. So a Google Timeline day gets the same
  kind of line file as a Waytrace recording.
- **Find my flights** (GPS history › Flights, on by default) finds each flight in
  those dates' points, works out which one it was and saves its path as its own
  KML (`--flights`), such as `IAH-DCA UAL2311 20250604.kml`: one track of
  longitude, latitude and altitude, with no times. A flight is a hop of 80 km or
  more between two airports, with points in the air or a break of 20 minutes or
  more (phone off). A long wait without points at the gate, where the GPS rests,
  doesn't matter, even if the phone then only gets a position or two in the air.
  Waytrace looks up the nonstop flights between those
  airports and keeps the ones that took off and landed when you did; points
  recorded in the air must also lie along the flight's path, far more closely
  than along any other flight's. While the GPS rests or has no signal, the
  recording's log also notes the rough positions iOS still gives (from wifi,
  mostly), one for each place with the last time there. They're too rough for the
  roads, but a flight that took off while you were still at the gate wasn't
  yours. If exactly one
  fits, it's saved; if several do, the run lists them and you tap the right
  one (with two flights to pick, the other one's stay after you pick). Two
  flights or more in one recording are each found, if the phone got a fix where
  you changed planes. Without one they'd look like one long nonstop: when it
  took an hour longer than a nonstop does, or no nonstop follows the points in
  the air, nothing is saved, and the run says it looks like a connection, so
  you can save each flight by number. The daily map's message names every
  flight that wasn't saved. Points on the plane, in the air or taxiing, never
  go into the road matching.
- **Flight** does the same for one flight by its number and the day it left
  (`--flight`).
- **Trains** (GPS history › Trips to include, on by default): each stretch that
  wasn't on foot is tried on OpenStreetMap's subway, light rail, railway and
  tram tracks. It was a train if one connected run of track fits its points,
  it starts and ends at stations on that track, and the track fits clearly
  better than any road (points beside the track, none where it's in a tunnel,
  a pause at each station). The ride is drawn on the track you were on, 7.5 m
  wide, tunnels included. Turned off, rides are left out of the map, not drawn
  as drives or walks. Tracks a few meters apart can't be told apart by GPS, so
  on a line with three or four of them it may pick the wrong one. The project
  README's Trains section has the details.
- **Wrong labels.** On a drive the phone says "walking" or "cycling" now and
  then. One such point used to cut the drive in two, with a gap across the cut
  (and a missing ramp, if that's where it was), and "cycling" kept a freeway
  drive off the freeway. Labels too fast to be right, or that last under a
  minute amid another one, are now corrected before matching; the project
  README has the limits.
- **The FlightAware key:** flights come from FlightAware's AeroAPI, which needs
  your own key and goes back 10 days. Get one at
  [flightaware.com/commercial/aeroapi](https://www.flightaware.com/commercial/aeroapi/)
  (the Personal plan; a flight costs a few cents of its free $5 a month) and
  paste it in Roads › Settings (the gear, top left). It's kept in the iPhone's Keychain:
  not in backups, exports or logs, and sent only to FlightAware. Without a key,
  the log notes the flight and the roads are mapped as usual.
- **When only you can tell which flight it was** (more than one fits, it may have
  been a connection, it took off before the recording began, or FlightAware has
  no such flight), a notice appears at the top of the **Record** tab. Tap it,
  then tap the flight you took and its path is saved; or enter its number, or
  say you don't need it. The notice goes away once that's done, and it isn't
  there for a flight Waytrace looks up again by itself.
- **Flights not saved yet:** a flight that was found but couldn't be saved by
  itself (no key, FlightAware out of reach, more than one fits, or it looks like
  a connection) is listed at the top of the **Flight** tab until its path is
  there or you swipe it away. Pick the right one, look it up again, or save it by
  number. One reminder comes two days before FlightAware's 10 days are over. When
  FlightAware was out of reach during an automatic map, it's also tried again by
  itself.
- **Map roads traveled** on a recording's page runs GPS history on that
  recording alone, with the GPS history tab's source and surface options, and
  the photos taken during it (with Use my photos on). If a list of photos can't
  be made, the run says so and goes on without it.
- **Run** shows the live log (cancel any time), the result on a map (Streets
  or Satellite, red pins for junctions left round, a line file's red line and
  photos) and share buttons for the
  KML. **Output files** lists every KML written, to show on the map, share or
  delete.
- **Same run from a terminal** shows the matching `python road_to_kml.py ...`
  command, so a run can be repeated on the computer.
- **Settings** has the FlightAware key, the Overpass server override and the mirror tally.
- **Nothing is overwritten.** If the output file already exists in the
  folder, `_2`, `_3`… is added and the log says so, as in road_to_kml.py.
  Names are kept to 120 characters (Windows allows 255, and paths 260 with
  the folder), so the files copy to a PC as they are.

Files live in the Files app under **On My iPhone › Waytrace › Road KML**
(imported inputs in its **Inputs** folder, runs' logs in **Logs**).

## Tests

Every GitHub build runs:

- **road_to_kml.py's own tests** (`road_to_kml/test_road_to_kml.py`, offline).
- **RoadKit's tests** (`cd RoadKit && swift test`): the port of
  test_road_to_kml.py with the same synthetic DC street grid and fakes.
- **The cross-check**: `road_to_kml/crosscheck.py` runs 42 jobs through the
  Python script (named roads, outlines, ramps, clips, TIGER/Line, Timeline and
  Waytrace-recording tracks, train rides, flights with stand-in FlightAware answers), and `CrossCheckTests` runs the same jobs through
  the Swift port and checks both draw the same road surface, file name and
  exit code, log the same trips and trains, and write the same flight files.
- **Alias parity**: about 27,000 road names expanded by road_aliases.py
  (recomputed with the current script by `make_alias_fixture.py`) must come
  out the same in Swift.
- **The app's tests on an iPhone simulator** (`WaytraceTests`): resting the
  GPS, turn points, photo placement, the daily map queue and reruns, signing
  expiry, run notifications and logs, the recording and backup warnings, unsaved
  flights, background pacing, the battery log, which recordings may be
  deleted, the photo-line KML and exports. They run inside the app, so the build also
  checks that it launches.

The `road_to_kml/` folder holds copies of the Python scripts for these checks.
The originals live in the Road to KML project; copy changes across so the two
stay in step.

---

## Code map

| File | Role |
|---|---|
| `LocationRecorder.swift` | Core Location setup, the 10 s / 10 m sampling and turn points, the battery log, relaunch and resume |
| `Startup.swift` | Launches before the phone's first unlock, and the marker of the recording that's going |
| `SamplingPolicy.swift` | The sampling settings and their defaults |
| `TrackStore.swift` | One CSV per recording in Documents/Tracks, appended per point |
| `RecordingKML.swift` | Each recording's line KML (with photos), saved beside its CSV, finished or so far; the only file of a recording the backup keeps |
| `TrackPoint.swift` | The point model, CSV format, time formats, distance maths |
| `MotionAnnotator.swift` | Walking/driving labels from Core Motion history |
| `Exporter.swift` | KML, Records.json, GPX, CSV and photo-map writers |
| `Logic/` | Rules without any iOS dependency, tested on their own: `StillnessDetector` (when the GPS rests and wakes), `TurnDetector`, `RecordingLog` (gaps, rests, battery), `PhotoPlacer`, `PhotoPath` (the Photos tab's KML), `Cleanup` (which recordings may be deleted), `LiveBackup` (when the recording in progress is copied), `DailyPlan` (the queue of maps, retries and reruns), `Rerun` (which maps to rerun), `Watchdog` (when to warn that a recording or the backup stopped), `UnsavedFlights`, `RunLogFile`, `SigningInfo`, `RunSummary`, `BackgroundPacer` |
| `MotionWatch.swift` | Live activity and step count while recording, for resting the GPS |
| `DailyRoads.swift` | The automatic daily road map, tried until it's complete, and reruns |
| `UpdateAsk.swift` | The question after an update |
| `Backup.swift` | Copies to the iCloud Drive folder, and deletes backed-up recordings from the phone |
| `Notifier.swift` | Every notification: runs, signing expiry, recording and backup trouble, flights |
| `RunKeepAlive.swift` | Keeps a Road to KML run alive in the background |
| `Logic/PhotoCheck.swift` | Check for photos again: compares the photos in a recording's KML with the library |
| `Logic/PhotoList.swift` | The photo list a GPS history run reads (`--photos`) |
| `PhotoLibrary.swift` | Reads photo times and places for the KML, the daily road map and the Photos tab |
| `Intents/` | Start and Stop Recording for Control Center, Shortcuts and Siri |
| `WaytraceControls/` | The widget extension holding the two Control Center buttons (iOS 18) |
| `Views/` | SwiftUI screens: main screen with RECORD/STOP, recording detail (with the battery chart), export sheet, Photos tab, settings, which flight you took (`FlightAnswer`). No screen has a button in its top right corner, which the owner's iPhone can't show: toolbar buttons go at the top left, **Save**, **Use point**, **Copy log** and **Cancel run** at the bottom, and a map's own buttons at its bottom right (`ScreenButtons.swift`) |
| `Roads/` | The Roads tab: forms (`RoadForms`), runs and output files (`RoadJobs`), their logs (`RunLogs`), flights not saved yet (`FlightReminders`), screens (`RoadsView`, `RunView`), the FlightAware key in the Keychain (`FlightKey`) |
| `RoadKit/` | Swift package: the port of road_to_kml.py, road_aliases.py, road_tracks.py, road_trains.py (`Tracks/Trains.swift`), road_flights.py (`Tracks/Flights.swift`), mirror_stats.py and county_fips.py, on GEOS (the library Shapely uses) |
| `RoadKit/Tests/` | The port of test_road_to_kml.py, with the same synthetic DC street grid, made-up subway line and offline fakes; the cross-check and alias parity tests |
| `WaytraceTests/` | The app's tests (run on a simulator) |
| `road_to_kml/` | Copies of the Python scripts, for the cross-check, and `make_airports.py`, which makes the airport list for both versions (`road_airports.py`, `Data/Airports.swift`) from OurAirports' public-domain data |
| `Waytrace/Assets.xcassets`, `Design/` | The app icon (default, dark and tinted), and `make_icon.py`, which draws it and `AppIcon.svg` |
