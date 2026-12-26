"""Create a synthetic one-track Bliss database for isolated native host tests."""
import sqlite3
import sys

db = sqlite3.connect(sys.argv[1])
features = [
    "Tempo", "Zcr", "MeanSpectralCentroid", "StdDevSpectralCentroid",
    "MeanSpectralRolloff", "StdDevSpectralRolloff", "MeanSpectralFlatness",
    "StdDevSpectralFlatness", "MeanLoudness", "StdDevLoudness",
    *(f"Chroma{number}" for number in range(1, 14)),
]
columns = ", ".join(f"{name} REAL" for name in features)
db.execute(f"CREATE TABLE TracksV2 (File TEXT, Genre TEXT, Ignore INTEGER, {columns})")
values = ["synthetic.flac", "Fixture", 0, *([0.1] * len(features))]
db.execute(f"INSERT INTO TracksV2 VALUES ({', '.join('?' for _ in values)})", values)
db.commit()
db.close()
