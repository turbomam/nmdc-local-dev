# nmdc-local-dev justfile
# Recipes for fetching NMDC MongoDB dumps from NERSC and restoring them locally.
# Copy .env.example to .env and fill in at least NERSC_USER before running.

set dotenv-load := true

# ---------- MongoDB connection ----------

# Primary inputs are decomposed, matching nmdc-runtime's env-var naming
# (MONGO_HOST, MONGO_PORT, MONGO_DBNAME, MONGO_USERNAME, MONGO_PASSWORD).
# Recipes assemble a mongodb:// URI from these; MONGO_URI can override the
# assembled URI entirely for cases like Atlas, SSH tunnels, or a different db.
# At restore time the target db is parsed back out of whatever URI is used,
# so MONGO_URI and MONGO_DBNAME can't silently diverge.
mongo_host     := env_var_or_default("MONGO_HOST", "localhost")
mongo_port     := env_var_or_default("MONGO_PORT", "27017")
mongo_dbname   := env_var_or_default("MONGO_DBNAME", "nmdc_lakehouse_prep")
mongo_username := env_var_or_default("MONGO_USERNAME", "")
mongo_password := env_var_or_default("MONGO_PASSWORD", "")

_mongo_auth         := if mongo_password != "" { mongo_username + ":" + mongo_password + "@" } else { "" }
_mongo_uri_assembled := "mongodb://" + _mongo_auth + mongo_host + ":" + mongo_port + "/" + mongo_dbname

mongo_uri := env_var_or_default("MONGO_URI", _mongo_uri_assembled)

# ---------- NERSC connection ----------

# sshproxy writes a short-lived SSH key (~/.ssh/nersc) and certificate
# (~/.ssh/nersc-cert.pub, 24h lifetime) pair. Refresh both with:
#   sshproxy -u <nersc-username>
# ssh -i <key-path> automatically loads the adjacent -cert.pub.
nersc_user := env_var_or_default("NERSC_USER", env_var_or_default("USER", ""))
nersc_key  := env_var_or_default("NERSC_SSH_KEY", "~/.ssh/nersc")
nersc_host := env_var_or_default("NERSC_HOST", "dtn01.nersc.gov")

# Which NERSC dump mirror to use: "prod" (default) or "test". Matches NMDC's
# bucket naming (nmdc-runtime-{prod,test}-mongo-backup).
nmdc_mongo_source := env_var_or_default("NMDC_MONGO_SOURCE", "prod")
nersc_dump_root   := "/global/cfs/cdirs/m3408/nmdc-mongodumps/from_google_cloud/nmdc-runtime-" + nmdc_mongo_source + "-mongo-backup"

# Preferred dump — "latest" resolves to the newest timestamp on NERSC.
# Override in .env (NMDC_DUMP=20260420_060655) or on the command line.
nmdc_dump := env_var_or_default("NMDC_DUMP", "latest")

_ssh_opts := "-o IdentitiesOnly=yes -o ConnectTimeout=10 -i " + nersc_key

# ---------- Recipes ----------

# List the last N dump timestamps on NERSC with total size (newest last).
# Expect ~0.5-1 second per dump — du has to scan every file in each directory.
# Complete dumps are ~3 GB; partial/failed ones are a few hundred MB.
list-dumps N="20":
    ssh {{_ssh_opts}} {{nersc_user}}@{{nersc_host}} \
        "cd {{nersc_dump_root}} && ls -1 | sort | tail -{{N}} | while read d; do du -sh \"\$d\"; done"

# Fetch only the schema-specified collections from a NERSC dump to
# DEST/<timestamp>/. Defaults to $NMDC_DUMP (or "latest"); override with the
# first positional arg. Uses rsync --files-from so only the ~34 files for the
# 17 schema collections are transferred (~1.2 GB of a ~3 GB dump).
# Usage: just fetch-dump                            (uses $NMDC_DUMP / latest)
#        just fetch-dump 20260418_060011
#        just fetch-dump latest /path/to/dumps
fetch-dump DUMP=nmdc_dump DEST="./local/dumps":
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "{{DUMP}}" = "latest" ]; then
        DUMP=$(ssh {{_ssh_opts}} {{nersc_user}}@{{nersc_host}} \
            "ls -1 {{nersc_dump_root}} | sort | tail -1")
        echo "Latest dump on NERSC: $DUMP"
    else
        DUMP="{{DUMP}}"
    fi
    mkdir -p "{{DEST}}/$DUMP"
    uv run python scripts/python/fetch_manifest.py | \
        rsync --archive --human-readable --progress --partial \
            --rsh "ssh {{_ssh_opts}}" \
            --files-from=- \
            {{nersc_user}}@{{nersc_host}}:{{nersc_dump_root}}/$DUMP/ \
            "{{DEST}}/$DUMP/"
    echo "Fetched to {{DEST}}/$DUMP/"

# Delete every fetched dump under ./local/dumps/.
clean-dumps:
    rm -rf ./local/dumps/*

# Drop the entire target database. Destructive — drops everything.
drop-db:
    mongosh "{{mongo_uri}}" --quiet --eval 'print("Dropping " + db.getName()); db.dropDatabase()'

# Print a per-collection doc-count summary for the target database.
verify-restore:
    mongosh "{{mongo_uri}}" --quiet --eval 'const colls = db.getCollectionNames().sort(); print(db.getName() + " has " + colls.length + " collections:"); colls.forEach(c => print("  " + c + ": " + db.getCollection(c).estimatedDocumentCount()))'

# List the nmdc-schema-specified collections (Database slots).
list-schema-collections:
    @uv run python scripts/python/schema_collections.py

# Restore a local dump directory (the parent, containing an nmdc/ subdir).
# When paired with `just fetch-dump`, only schema-specified collections are
# present on disk so mongorestore naturally loads just those. Files from the
# dump's internal "nmdc" namespace are renamed to the target db derived from
# MONGO_URI's path (default: nmdc_lakehouse_prep).
# Usage: just restore-dump                         (newest dir under ./local/dumps/)
#        just restore-dump ./local/dumps/YYYYMMDD_HHMMSS
# Override the target db with either MONGO_DBNAME=foo or a full MONGO_URI
# whose path points at the intended db — both stay consistent because the
# target db is parsed out of MONGO_URI at runtime.
restore-dump DUMP_DIR="":
    #!/usr/bin/env bash
    set -euo pipefail
    DIR="{{DUMP_DIR}}"
    if [ -z "$DIR" ]; then
        latest=$(ls -1 ./local/dumps/ 2>/dev/null | sort | tail -1 || true)
        if [ -z "$latest" ]; then
            echo "No dumps in ./local/dumps/. Run 'just fetch-dump' first." >&2
            exit 1
        fi
        DIR="./local/dumps/$latest"
        echo "Restoring from newest local dump: $DIR"
    fi
    # mongorestore treats the URI path as an implicit --db that confuses
    # namespace rewriting. Split into (a) server_uri (no path) for --uri and
    # (b) target_db (the path segment) for --nsTo, so MONGO_URI is the single
    # source of truth for the target database.
    read server_uri target_db < <(python3 -c 'import sys, urllib.parse as u; p=u.urlparse(sys.argv[1]); print(u.urlunparse(p._replace(path="")), p.path.lstrip("/").split("?")[0])' "{{mongo_uri}}")
    if [ -z "$target_db" ]; then
        echo "MONGO_URI must include a database name in the path, e.g. mongodb://localhost:27017/nmdc_lakehouse_prep" >&2
        exit 1
    fi
    echo "Restoring into database: $target_db"
    mongorestore \
        --uri "$server_uri" \
        --gzip --drop --verbose --stopOnError \
        --nsFrom "nmdc.*" --nsTo "$target_db.*" \
        --dir "$DIR"
