"""Realistic sample data for the mock Hub, so every part of the page shows in a local preview.

Off by default (the simulator test runs on the plain 45-second episode). Turn it on with
MOCK_SCENARIO=full when starting mock_hub.py, or switch while it runs: GET /mock/scenario/<name>.

Scenarios:
  full     a busy morning: overdue + due reminders, events today and over two weeks, bin night,
           snow tomorrow, 4 episodes with chapters, a News page that matches the chapters
  problems same as full, plus a connector down and a Claude incident
  empty    nothing planned, no reminders, no episodes, no news (empty states)
  error    every Today card fails (calendar, reminders, weather unavailable)

A-73 road report and weather at drive time (the "road" and "drive" keys of /api/hub/today, same shapes as
calendar-mcp roads.py and drive_weather.py): full = four bare segments and calm drive windows; problems = the
Beauceville-Scott segment snow covered with reduced visibility, and freezing rain near Québec City this morning;
empty = both null (nothing reported); error = both {"error": ...}.

Chores (GET/POST /api/hub/routines, same shape and rules as calendar-mcp hub.routines_data()): full = hair wash last
done 3 days ago (due today) and last weekend's chores done; problems = hair wash last done 9 days ago, nothing else
done (on a Saturday or Sunday: two weekly chores + hair wash due); empty = every chore done, nothing due today
except a money check on its day (savings-rate check on a Sunday, net worth check on the 1st: just that row);
error = the server's error shape. A POST tick changes the mock's in-memory state until the scenario is switched.

Weather alerts (the "alerts" key of /api/hub/today, same shape as calendar-mcp alerts.fetch_alerts()): full = no alerts,
problems = a snowfall warning for Beauce and the same warning for Québec City, plus a watch; empty = null;
error = {"error": ...}.

What's new (GET /api/hub/changelog): full = newest entry dated the sample day (the "New" pill shows),
problems = newest entry 3 days old (no pill), empty = empty lists, error = the server's error shape.

The data is built around the Toronto date the request is made on (or MOCK_DAY=YYYY-MM-DD when set: the
screenshot harness passes a weekday, so the drive line shows); GET /mock/day returns it, so a
Playwright script can freeze the page clock there: page.clock.setFixedTime(day + 'T05:10:00-05:00')
with timezoneId 'America/Toronto'.
"""
# (The fixed fixture scenarios "snowy" and "bin-eve" in fixtures/api/ are separate: calendar-mcp's tests/shoot.py uses them.)
from __future__ import annotations

import os
from datetime import date, datetime, timedelta, timezone

TZ = timezone(timedelta(hours=-5))   # Toronto in winter (EST)


def today() -> date:
    day = os.environ.get("MOCK_DAY", "").strip()
    return date.fromisoformat(day) if day else datetime.now(TZ).date()


def at(d: date, hm: str) -> str:
    return f"{d.isoformat()}T{hm}:00-05:00"


def weather(d0: date) -> dict:
    # (code, hi, lo, pop, rain mm, snow cm, gust km/h)
    plan = [(71, -9, -17, 60, 0, 1.2, 38), (75, -6, -12, 90, 0, 14, 52), (3, -8, -19, 20, 0, 0, 41),
            (0, -12, -24, 0, 0, 0, 30), (2, -7, -18, 10, 0, 0, 28), (73, -4, -11, 80, 0, 6, 64),
            (61, 1, -3, 70, 12, 0, 45), (3, -2, -9, 30, 0, 0.4, 33), (0, -10, -21, 0, 0, 0, 22),
            (1, -8, -16, 10, 0, 0, 25), (71, -5, -13, 50, 0, 2, 31), (3, -3, -10, 30, 0, 0, 36),
            (45, -1, -6, 20, 0, 0, 18), (0, -11, -22, 0, 0, 0, 20), (2, -9, -17, 10, 0, 0, 26)]
    days = []
    for i, (code, hi, lo, pop, rain, snow, gust) in enumerate(plan):
        d = d0 + timedelta(days=i)
        days.append({"date": d.isoformat(), "code": code, "hi": hi, "lo": lo, "pop": pop, "rain": rain,
                     "snow": snow, "sunrise": f"{d.isoformat()}T07:2{i % 4}", "sunset": f"{d.isoformat()}T16:0{i % 6}",
                     "daylight": 31560 - i * 40, "gust": gust})
    y = dict(days[2], date=(d0 - timedelta(days=1)).isoformat())
    now = datetime.now().replace(minute=0, second=0, microsecond=0)   # the next 12 hours (the strip on Today)
    temps, codes = [-14, -14, -13, -12, -11, -10, -10, -9, -10, -11, -12, -13], [71, 71, 73, 73, 3, 3, 2, 2, 3, 71, 71, 71]
    hours = [{"t": (now + timedelta(hours=i)).strftime("%Y-%m-%dT%H:%M"), "temp": temps[i], "code": codes[i],
              "pop": [60, 70, 80, 60, 30, 20, 10, 0, 10, 40, 50, 60][i], "day": 7 <= (now + timedelta(hours=i)).hour < 16}
             for i in range(12)]
    return {"now": {"temp": -14.3, "feels": -22.1, "code": 71, "wind": 17, "gust": 38, "day": False},
            "yesterday": y, "days": days, "hours": hours}


def events(d0: date) -> list:
    D = lambda n: d0 + timedelta(days=n)
    ev = lambda title, cal, s, e, loc="", allday=False: {"title": title, "calendar": cal, "start": s, "end": e,
                                                       "all_day": allday, "location": loc}
    out = [
        ev("Fleur de Lys jobsite", "Travail", at(D(0), "06:30"), at(D(0), "15:00"), "Fleur de Lys, Québec"),
        ev("Toolbox meeting", "Travail", at(D(0), "06:30"), at(D(0), "06:45"), "Trailer B"),
        ev("Easy run, 5 km", "Entraînement", at(D(0), "17:30"), at(D(0), "18:10"), "Parc des Sentiers"),
        ev("Collecte bac bleu (recyclage)", "Collecte", D(1).isoformat(), D(2).isoformat(), "", True),
        ev("Fleur de Lys jobsite", "Travail", at(D(1), "06:30"), at(D(1), "15:00"), "Fleur de Lys, Québec"),
        ev("CCQ exam prep: grounding", "Études", at(D(1), "19:00"), at(D(1), "20:00"), "Chapter 10, CEQ"),
        ev("Souper chez mes parents", "Famille", at(D(2), "17:30"), at(D(2), "20:00"), "Saint-Georges"),
        ev("Dentiste", "Perso", at(D(3), "15:30"), at(D(3), "16:15"), "Clinique dentaire Beauce"),
        ev("Fleur de Lys jobsite", "Travail", at(D(4), "06:30"), at(D(4), "15:00"), "Fleur de Lys, Québec"),
        ev("Run: intervals 6 × 400 m", "Entraînement", at(D(5), "17:30"), at(D(5), "18:15"), "Parc des Sentiers"),
        ev("Moka: vet checkup", "Perso", at(D(6), "10:00"), at(D(6), "10:30"), "Hôpital vétérinaire"),
        ev("Collecte bac brun (compost)", "Collecte", D(8).isoformat(), D(9).isoformat(), "", True),
        ev("Party de Noël TéléAlarme", "Travail", at(D(9), "18:00"), at(D(9), "23:00"), "Cabane à Pierre"),
        ev("Fleur de Lys jobsite", "Travail", at(D(10), "06:30"), at(D(10), "15:00"), "Fleur de Lys, Québec"),
        ev("Vacances de Noël", "Perso", D(12).isoformat(), D(16).isoformat(), "", True),
        ev("Collecte bac noir (déchets)", "Collecte", D(13).isoformat(), D(14).isoformat(), "", True),
    ]
    return out


def reminders(d0: date) -> dict:
    D = lambda n: d0 + timedelta(days=n)
    items = [
        {"id": "r1", "title": "Renew the truck parking permit", "due": at(D(-2), "09:00"), "list": "Perso", "priority": "none"},
        {"id": "r2", "title": "Call the CCQ about the exam date", "due": at(D(0), "12:00"), "list": "Travail", "priority": "none"},
        {"id": "r3", "title": "Wash hair", "due": at(D(0), "00:00"), "list": "Routine", "priority": "none"},
        {"id": "r4", "title": "Groceries + cat litter", "due": at(D(1), "00:00"), "list": "Maison", "priority": "none"},
        {"id": "r5", "title": "Order Christmas gift for Mom", "due": None, "list": "Perso", "priority": "high"},
        {"id": "r6", "title": "Meal prep for the week", "due": at(D(3), "14:00"), "list": "Maison", "priority": "none"},
        {"id": "r7", "title": "Print the garage shelf brackets", "due": None, "list": "Projets", "priority": "none"},
        {"id": "r8", "title": "Return the Amazon box", "due": None, "list": "Perso", "priority": "none"},
        {"id": "r9", "title": "Laundry", "due": at(D(4), "00:00"), "list": "Routine", "priority": "none"},
    ]
    return {"items": items, "received_at": (datetime.now(TZ) - timedelta(minutes=40)).isoformat()}


# show notes as the server derives them from each script (hub.ep_topic / hub.ep_blurb): the Brief page shows them
SHOW_NOTES = [   # what the server sends: the explainer's opening as the description
    ("Data centre power rates", "Why would data centres get their own electricity rate? Start with the size of the load."),
    ("How Quebec decides how much wood it can cut", "The idea is called the allowable cut, or possibilités forestières. "
     "Think of a forest like a savings account."),
    ("Today's big interest rate call", "Why would the Bank of Canada raise rates because oil got expensive? "
     "Let's build it up."),
    ("", "Here's your brief, in eleven sections. Weather, the roads, daylight, and your day. Then local news, Canada, "
     "the world, and tech and AI."),
]


def episodes(d0: date, size: int) -> list:
    names = ["Daily Brief"] * 4
    out = []
    for i in range(4):
        d = d0 - timedelta(days=i)
        topic, blurb = SHOW_NOTES[i]
        out.append({"id": d.isoformat(), "title": names[i], "published": at(d, "05:02"),
                    "seconds": 45, "bytes": size, "vtt": True, "blurb": blurb, "topic": topic})
    return out


NEWS = """episode: {day}
## Local
### Route 173 roadwork pauses for the winter
The ministry stopped the widening work near Vallée-Jonction until April. The two-lane detour is gone, so the morning drive is back to normal.
**Why it matters to you:** about 6 minutes back on the way to Québec.
Source: [Ministère des Transports](https://www.transports.gouv.qc.ca)

### Saint-Georges sets 2027 tax rate
Council froze the residential rate; garbage pickup moves to every two weeks in January.

## Canada
### Bank of Canada holds at 2.25%
The bank kept its key rate and said it sees inflation near 2% through next year.
**Why it matters to you:** variable loan payments stay the same this winter.

## Tech and AI
### Apple ships iOS 26.2
Adds Live Activities for third-party timers and fixes a battery drain on iPhone 16.

## The explainer
### How a rate hold works
When the central bank holds, banks keep their prime rate, so anything tied to prime (lines of credit, variable mortgages) costs the same.

## Questions from the drive
### Is a 20 A circuit OK for a garage heater?
Depends on the heater: a 4 kW 240 V unit draws about 16.7 A, which is over 80% of a 20 A breaker on continuous load. Use a 30 A circuit with #10 copper.
Source: CEQ 2024, Section 62

### Why does the CCQ exam use the 2018 code book?
It doesn't any more: since 2025 the exam follows the CEQ 2024.
"""

NEWS_OLD = """episode: {day}
## Local
### Snow-clearing contract renewed
The city kept the same contractor for three more years.

## Tech and AI
### Bambu firmware adds pause on jam
The P2S now pauses and pings the app when the filament jams.
"""


def vtt() -> str:
    lines = [
        "Good morning, Xavier.", "Here's the map: weather, roads, your day, then the news.",
        "Section one of seven.", "Weather.", "Minus fourteen this morning, feeling like minus twenty-two.",
        "Snow tomorrow: about fourteen centimetres.", "Section two of seven.", "Roads.",
        "Route 73 is clear to Québec; plan an extra ten minutes tomorrow.", "Section three of seven.", "Your day.",
        "Fleur de Lys from six thirty, toolbox meeting first.", "An easy five-kilometre run at five thirty.",
        "Tonight: blue bin out.", "Section four of seven.", "Local.",
        "Roadwork on Route 173 pauses for the winter.", "Section five of seven.", "Canada.",
        "The Bank of Canada holds at two and a quarter percent.", "Section six of seven.", "Tech and AI.",
        "Apple ships iOS 26.2.", "Section seven of seven.", "Wrap.", "That's it. Drive safe.",
    ]
    step = 45 / len(lines)
    out = ["WEBVTT", ""]
    for i, s in enumerate(lines):
        a, b = i * step, (i + 1) * step
        f = lambda t: f"00:00:{int(t):02d}.{int((t % 1) * 1000):03d}"
        out += [f"{f(a)} --> {f(b)}", s, ""]
    return "\n".join(out)


STATUS_OK = {"connectors": {"items": [{"name": n, "ok": True, "ms": 120, "detail": "Running"} for n in
                                      ("PC", "Calendar & Hub", "Spotify", "Onshape", "Garmin", "Intervals.icu")],
                            "checked": None},
             "claude": {"indicator": "none", "description": "All Systems Operational", "components": [], "incidents": []}}


def status(scenario: str) -> dict:
    import copy
    s = copy.deepcopy(STATUS_OK)
    s["connectors"]["checked"] = datetime.now(TZ).isoformat()
    if scenario == "problems":
        s["connectors"]["items"][0] = {"name": "PC", "ok": False, "ms": 30000, "detail": "The PC isn't answering"}
        s["claude"] = {"indicator": "minor", "description": "Partially Degraded Service",
                       "components": [{"name": "Claude Code", "status": "degraded_performance"}],
                       "incidents": [{"name": "Elevated errors on Claude Opus", "status": "investigating",
                                      "impact": "minor", "updated": datetime.now(TZ).isoformat(),
                                      "url": "https://status.claude.com"}]}
    s["now"] = datetime.now(TZ).isoformat()
    return s


# A-73, south to north (the live Québec 511 names). (id, from, to)
SEGMENTS = [(6211, "Junction of highway 73 and route 204 in Saint-Georges", "Beauceville, highway 73"),
            (6161, "Beauceville, highway 73", "Scott"),
            (6141, "Scott", "Lévis Charny sector"),
            (6121, "Lévis Charny sector", "Pierre-Laporte Bridge in Québec")]
ROAD_SOURCE = "Québec 511 (MTMD), CC-BY 4.0"


def road(d0: date, scenario: str) -> dict | None:
    """/api/hub/today "road", same shape as calendar-mcp roads.parse_conditions() + fetched."""
    if scenario == "empty":
        return None
    if scenario == "error":
        return {"error": "road data took over 8 s"}
    since = ["03:58", "04:12", "04:31", "04:52"]
    segs = []
    for (sid, a, b), hm in zip(SEGMENTS, since):
        segs.append({"id": sid, "from": a, "to": b, "surface": "Bare and Dry", "surface_code": "DS",
                     "visibility": "Good", "visibility_code": "B", "since": at(d0, hm), "level": 0, "bare": True})
    if scenario == "problems":
        segs[1].update(surface="Snow Covered", surface_code="E", visibility="Reduced", visibility_code="R",
                       since=at(d0, "04:40"), level=2, bare=False)
    worst = next((s for s in segs if s["level"] > 0), None)
    return {"segments": segs, "worst": worst, "source": ROAD_SOURCE,
            "stats": {"features": 1312, "route_73": 9}, "fetched": at(d0, "05:02")}


def works(d0: date, scenario: str) -> dict | None:
    """/api/hub/today "works", same shape as calendar-mcp works.parse_works() + fetched (south to north)."""
    if scenario == "empty":
        return None
    if scenario == "error":
        return {"error": "works data took over 8 s"}
    lane = {"kind": "event", "text": "Mesures préventives — A-73 à la hauteur route du Golf (Fermeture de 1 voie sur 2)",
            "where": "Beauceville", "direction": "SUD", "since": at(d0 - timedelta(days=2), "07:00"),
            "until": (d0 + timedelta(days=5)).isoformat() + "T17:00:00-05:00", "closure": False, "lat": 46.2}
    items = [lane]
    if scenario == "problems":
        items.append({"kind": "event", "text": "Accident — Autoroute fermée entre les sorties 81 et 101",
                      "where": "Sainte-Marie", "direction": "NORD", "since": at(d0, "04:35"), "until": None,
                      "closure": True, "lat": 46.44})
    return {"items": items, "closure": any(i["closure"] for i in items), "source": "Québec 511 (DonnéesQuébec)",
            "stats": {"events": 4, "works": 12, "route_73": len(items)}, "fetched": at(d0, "05:02")}


def drive(d0: date, scenario: str) -> dict | None:
    """/api/hub/today "drive", same shape as calendar-mcp drive_weather.fetch(): today's and tomorrow's windows."""
    if scenario == "empty":
        return None
    if scenario == "error":
        return {"error": "weather service error: timeout"}

    def p(name, snow=0.0, feels=-21, gust=31, vis=9000, fr=False):
        return {"name": name, "snow_cm": snow, "feels_min": feels, "gust_max": gust, "vis_min_m": vis, "freezing_rain": fr}

    plan = [(d0, "am", "04:00", "07:00", [p("Saint-Georges", 0.2, -22, 28), p("Québec City", 0, -20, 34)]),
            (d0, "pm", "14:00", "18:00", [p("Saint-Georges", 0, -13, 36), p("Québec City", 0, -12, 40)]),
            (d0 + timedelta(days=1), "am", "04:00", "07:00", [p("Saint-Georges", 1.4, -16, 41), p("Québec City", 0.8, -15, 45)]),
            (d0 + timedelta(days=1), "pm", "14:00", "18:00", [p("Saint-Georges", 1.6, -9, 52, 2400), p("Québec City", 1.1, -8, 49)])]
    if scenario == "problems":
        plan[0] = (d0, "am", "04:00", "07:00", [p("Saint-Georges", 0.4, -9, 38), p("Québec City", 0, -7, 44, 800, True)])
    windows = []
    for day, part, a, b, places in plan:
        why = ""
        if any(x["freezing_rain"] for x in places):
            why = "Freezing rain near " + next(x["name"] for x in places if x["freezing_rain"])
        elif max(x["snow_cm"] for x in places) >= 2:
            top = max(places, key=lambda x: x["snow_cm"])
            why = f"{top['snow_cm']:g} cm of snow near {top['name']}"
        windows.append({"date": day.isoformat(), "part": part, "from": a, "to": b, "places": places,
                        "notable": bool(why), "why": why})
    return {"windows": windows, "stats": {"places": 2, "hours": 48}, "source": "Open-Meteo", "fetched": at(d0, "05:02")}

ALERT_SOURCE = "Environment Canada"


def alerts(d0: date, scenario: str) -> dict | None:
    """/api/hub/today "alerts", same shape as calendar-mcp alerts.fetch_alerts() (warnings first)."""
    if scenario == "empty":
        return None
    if scenario == "error":
        return {"error": "weather alerts can't be read (Beauce: alert data for Beauce took over 8 s; Québec: alert data for Québec took over 8 s)"}
    items = []
    if scenario == "problems":
        end = at(d0 + timedelta(days=1), "18:00")
        text = ("Snowfall, with total amounts of 15 to 25 cm is expected.\n"
                "Where: {where}.\n"
                "When: tonight to tomorrow evening.\n"
                "Rapidly accumulating snow could make travel difficult over some locations. Visibility may be suddenly reduced at times in heavy snow.")
        items = [
            {"place": "Beauce", "kind": "warning", "title": "Snowfall warning", "text": text.format(where="Saint-Georges and Beauceville"),
             "issued": at(d0, "04:47"), "expires": end, "area": "Beauce", "colour": "yellow", "code": "SFW"},
            {"place": "Québec", "kind": "warning", "title": "Snowfall warning", "text": text.format(where="Québec City and Lévis"),
             "issued": at(d0, "04:47"), "expires": end, "area": "Québec", "colour": "yellow", "code": "SFW"},
            {"place": "Québec", "kind": "watch", "title": "Freezing rain watch",
             "text": "Freezing rain is possible.\nWhen: tomorrow night.\nSurfaces such as highways, roads, walkways and parking lots may become icy and slippery.",
             "issued": at(d0, "04:47"), "expires": at(d0 + timedelta(days=2), "06:00"), "area": "Québec", "colour": None, "code": "FRWA"},
        ]
    return {"items": items, "source": ALERT_SOURCE, "fetched": at(d0, "05:02")}


def today_payload(scenario: str) -> dict:
    d0 = today()
    nowiso = datetime.now(TZ).isoformat()
    if scenario == "error":
        e = {"error": "Couldn't reach iCloud"}
        return {"weather": {"error": "Open-Meteo timed out"}, "calendar": e, "reminders": {"error": "No snapshot yet"},
                "hours": {}, "road": road(d0, scenario), "works": works(d0, scenario), "drive": drive(d0, scenario),
                "alerts": alerts(d0, scenario), "now": nowiso}
    if scenario == "empty":
        return {"weather": weather(d0), "calendar": {"events": [], "days": 15},
                "reminders": {"items": [], "received_at": nowiso}, "hours": {}, "road": None, "works": None, "drive": None, "alerts": None, "now": nowiso}
    return {"weather": weather(d0), "calendar": {"events": events(d0), "days": 15},
            "reminders": reminders(d0), "hours": {}, "road": road(d0, scenario), "works": works(d0, scenario),
            "drive": drive(d0, scenario), "alerts": alerts(d0, scenario),
            "now": nowiso}


def state_payload(scenario: str, size: int) -> dict:
    d0 = today()
    nowiso = datetime.now(TZ).isoformat()
    if scenario in ("empty", "error"):
        return {"episodes": [], "notes": [], "files": [], "projects": [], "target": 40, "now": nowiso}
    eps = episodes(d0, size)
    notes = [{"id": "news-" + eps[0]["id"], "title": "News", "folder": "News", "body": NEWS.format(day=eps[0]["id"]),
              "created": nowiso, "updated": nowiso},
             {"id": "news-" + eps[1]["id"], "title": "News", "folder": "News", "body": NEWS_OLD.format(day=eps[1]["id"]),
              "created": nowiso, "updated": nowiso}]
    return {"episodes": eps, "notes": notes, "files": [], "projects": [], "target": 40, "now": nowiso}


CHANGES = [
    "Today shows the drive-time weather at both ends of the road.",
    "Today opens fast even when the road report is slow to answer.",
    "The Week tab marks snow and strong gusts with a warning line.",
    "Roadmap and nightly team set up.",
]
NEXT = [
    {"title": "Snow day card", "why": "a big snowfall shows up early with the time to leave"},
    {"title": "Bin night reminder", "why": "a quiet nudge the evening before pickup, only when it matters"},
    {"title": "Play the brief from Siri", "why": "start today's brief hands-free in the truck"},
]


def changelog(scenario: str) -> dict:
    """GET /api/hub/changelog, same shape as calendar-mcp hub.changelog_data()."""
    import hashlib
    d0 = today()
    nowiso = datetime.now(TZ).isoformat()
    if scenario == "error":
        return {"entries": [], "next": [], "newest": None, "error": "CHANGELOG.md: FileNotFoundError", "now": nowiso}
    if scenario == "empty":
        return {"entries": [], "next": [], "newest": None, "now": nowiso}
    first = d0 - timedelta(days=3 if scenario == "problems" else 0)
    dates = [first, first - timedelta(days=1), first - timedelta(days=1), first - timedelta(days=4)]
    entries = [{"id": hashlib.sha1(f"{d.isoformat()}|{t}".encode()).hexdigest()[:10], "date": d.isoformat(), "text": t}
               for d, t in zip(dates, CHANGES)]
    return {"entries": entries, "next": NEXT, "newest": entries[0]["date"], "now": nowiso}


ROUTINES = [
    {"id": "laundry", "title": "Laundry", "weekday": 6},
    {"id": "meal-prep", "title": "Meal prep", "weekday": 6},
    {"id": "groceries", "title": "Groceries", "weekday": 5},
    {"id": "cat-litter", "title": "Cat litter", "weekday": 5},
    {"id": "hair-wash", "title": "Hair wash", "every_days": 3},
    {"id": "savings-rate", "title": "Savings-rate check", "weekday": 6, "kind": "money"},
    {"id": "net-worth", "title": "Net worth check", "monthday": 1, "kind": "money"},
]


def _due(rule: dict, done: list, day: date) -> bool:
    ds = day.isoformat()
    if "weekday" in rule:
        return day.weekday() == rule["weekday"] and ds not in done
    if "monthday" in rule:
        return day.day == rule["monthday"] and ds not in done
    past = [d for d in done if d <= ds]
    return not past or (day - date.fromisoformat(max(past))).days >= rule["every_days"]


def routines_done(scenario: str) -> dict:
    """The starting tick history {id: [ISO dates]} for a sample scenario."""
    d0 = today()
    last = lambda wd: (d0 - timedelta(days=(d0.weekday() - wd) % 7 or 7)).isoformat()   # that weekday, before today
    if scenario == "full":
        return {"laundry": [last(6)], "meal-prep": [last(6)], "groceries": [last(5)], "cat-litter": [last(5)],
                "hair-wash": [(d0 - timedelta(days=3)).isoformat()]}
    if scenario == "problems":
        return {"hair-wash": [(d0 - timedelta(days=9)).isoformat()]}
    if scenario == "empty":   # chores only: the money checks stay due on their day (a Sunday, the 1st)
        return {r["id"]: [d0.isoformat()] for r in ROUTINES if "kind" not in r}
    return {}


def routines(scenario: str, done: dict, days: int = 15) -> dict:
    """GET /api/hub/routines for a sample scenario, from its tick history."""
    d0 = today()
    if scenario == "error":
        return {"error": "routines.json: PermissionError"}
    done = {r["id"]: sorted(done.get(r["id"], [])) for r in ROUTINES}
    return {"rules": ROUTINES, "done": {k: (v[-1] if v else None) for k, v in done.items()},
            "due": [r["id"] for r in ROUTINES if _due(r, done[r["id"]], d0)],
            "days": [{"date": (d0 + timedelta(days=i)).isoformat(),
                      "due": [r["id"] for r in ROUTINES if _due(r, done[r["id"]], d0 + timedelta(days=i))]}
                     for i in range(days)],
            "now": at(d0, datetime.now(TZ).strftime("%H:%M"))}
