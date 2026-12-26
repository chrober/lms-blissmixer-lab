"""Create a tiny, synthetic Lyrion listening-history database for CI."""
import hashlib
import sqlite3
import sys

connection = sqlite3.connect(sys.argv[1])
connection.execute("CREATE TABLE tracks_persistent (urlmd5 TEXT PRIMARY KEY, playCount INTEGER, lastPlayed INTEGER, added INTEGER)")
for name, count, played, added in [("unmatched", 12, 1790000000, 1700000000), ("track-match", 1, 1500000000, 1790000000)]:
    digest = hashlib.md5(name.encode("utf-8"), usedforsecurity=False).hexdigest()
    connection.execute("INSERT INTO tracks_persistent VALUES (?, ?, ?, ?)", (digest, count, played, added))
connection.commit()
connection.close()
