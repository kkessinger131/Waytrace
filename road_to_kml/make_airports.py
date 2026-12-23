#!/usr/bin/env python3
"""
make_airports.py: builds the airport table road_flights.py and RoadKit use to see where a
flight started and ended.

    python make_airports.py airports.csv

airports.csv is OurAirports' list (public domain):
https://davidmegginson.github.io/ourairports-data/airports.csv
Only airports with scheduled airline service and an IATA code are kept. Writes
road_airports.py here and RoadKit/Sources/RoadKit/Data/Airports.swift.
"""
import csv
import os
import sys
from datetime import date

HERE = os.path.dirname(os.path.abspath(__file__))


def rows(path):
    out = []
    with open(path, encoding="utf-8", newline="") as fh:
        for a in csv.DictReader(fh):
            iata = a["iata_code"].strip().upper()
            if a["scheduled_service"] != "yes" or not a["type"].endswith("_airport") or len(iata) != 3:
                continue
            gps = a["gps_code"].strip().upper()
            icao = a["icao_code"].strip().upper() or (gps if len(gps) == 4 else "") or iata
            out.append((iata, icao, float(a["latitude_deg"]), float(a["longitude_deg"])))
    return sorted(out)


def main():
    data = rows(sys.argv[1])
    lines, cur = [], []
    for iata, icao, lat, lon in data:
        cur.append(f"{iata} {icao} {lat:.3f} {lon:.3f}")
        if len(cur) == 6:
            lines.append(";".join(cur))
            cur = []
    if cur:
        lines.append(";".join(cur))
    body = "\n".join(lines)
    today = date.today().isoformat()
    with open(os.path.join(HERE, "road_airports.py"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(f'''"""
road_airports.py: every airport with scheduled airline service (OurAirports, public domain),
for road_flights.py. Written by make_airports.py; "IATA ICAO latitude longitude".
"""
AIRPORTS_UPDATED = "{today}"
_DATA = """
{body}
"""


def _parse():
    out = []
    for item in _DATA.replace("\\n", ";").split(";"):
        if item:
            iata, icao, lat, lon = item.split(" ")
            out.append((iata, icao, float(lat), float(lon)))
    return out


AIRPORTS = _parse()        # (IATA, ICAO, lat, lon)
''')
    swift = os.path.join(HERE, "..", "RoadKit", "Sources", "RoadKit", "Data", "Airports.swift")
    with open(swift, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(f'''import Foundation

// road_airports.py: every airport with scheduled airline service (OurAirports, public domain).
// Written by road_to_kml/make_airports.py; "IATA ICAO latitude longitude".

struct Airport: Equatable, Sendable {{
    let iata: String, icao: String
    let lat: Double, lon: Double

    static let updated = "{today}"

    static let all: [Airport] = data.split(whereSeparator: {{ $0 == ";" || $0 == "\\n" }}).compactMap {{ item in
        let p = item.split(separator: " ")
        guard p.count == 4, let lat = Double(p[2]), let lon = Double(p[3]) else {{ return nil }}
        return Airport(iata: String(p[0]), icao: String(p[1]), lat: lat, lon: lon)
    }}
}}

private let data = """
{body}
"""
''')
    print(f"{len(data)} airports")


if __name__ == "__main__":
    main()
