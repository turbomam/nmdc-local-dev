# nmdc-local-dev

Local dev setup for NMDC — justfile recipes for fetching nightly NMDC
MongoDB dumps from NERSC, restoring them locally, and verifying the result.

This is a personal toolbox. The production ETL pipeline lives in
[microbiomedata/nmdc-lakehouse](https://github.com/microbiomedata/nmdc-lakehouse),
which reads from the live NMDC MongoDB in GCP. Use this repo when you need
a local snapshot for development or debugging and have NERSC `m3408` access.

## Prerequisites

| Dependency | Purpose |
|---|---|
| [MongoDB server](https://www.mongodb.com/docs/manual/installation/) | local database |
| [MongoDB Database Tools](https://www.mongodb.com/docs/database-tools/) | `mongorestore` |
| [`mongosh`](https://www.mongodb.com/docs/mongodb-shell/) | post-restore verification |
| [`rsync`](https://rsync.samba.org/) | resumable dump transfer from NERSC |
| [`just`](https://just.systems/) | recipe runner |
| [`uv`](https://docs.astral.sh/uv/) | Python / environment manager |

You also need a NERSC account with `m3408` (NMDC) project membership.
See [docs/mongodb-setup.md](docs/mongodb-setup.md) for the full walkthrough.

## Quick start

```bash
cp .env.example .env
# edit .env: set NERSC_USER at minimum

uv sync
sshproxy -u <your-nersc-username>   # refresh 24h SSH cert

just list-dumps                     # see what's available
just fetch-dump                     # fetch latest (schema collections only, ~1.2 GB)
just restore-dump                   # restore into nmdc_lakehouse_prep
just verify-restore                 # check collection counts
```

## Recipes

```
just list-dumps [N]          list last N dump timestamps on NERSC (default 20)
just fetch-dump [TS] [DEST]  fetch schema collections from a dump
just restore-dump [DIR]      mongorestore into the local target db
just verify-restore          print per-collection doc counts
just drop-db                 drop the target database (destructive)
just clean-dumps             delete all locally fetched dumps
just list-schema-collections print the 17 nmdc-schema Database slots
```
