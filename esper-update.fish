# Fish shell function: sync the Noctalia esper plugin from a LOCAL clone, hot-reload it, and verify the reload.
# No network: the plugin files are rsynced from a local working tree (uncommitted
# changes included), so this deploys exactly what is on disk on this machine.
# Install once with either:
#   cp esper-update.fish ~/.config/fish/functions/esper-update.fish     (from a clone of this repo)
#   curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-esper/main/esper-update.fish -o ~/.config/fish/functions/esper-update.fish
# Then after every local change just run:  esper-update [local-clone]
#   [local-clone] defaults to $ESPER_LOCAL, else ~/Projects/noctalia-esper
# The function exits 0 only after a fresh "brain loaded v" line appears in the Noctalia log with the expected version; otherwise it warns and exits 1.

function esper-update --description "Sync esper from a local clone and hot-reload it in Noctalia (no network)"
    set -l plugin nikitapz/esper
    set -l localdir ~/.local/share/noctalia/plugins/esper
    set -l source nikitapz
    # local clone whose working tree is the update source: argv[1] wins,
    # then $ESPER_LOCAL, then the default repo location
    set -l clone ~/Projects/noctalia-esper
    if set -q ESPER_LOCAL; and test -n "$ESPER_LOCAL"
        set clone $ESPER_LOCAL
    end
    if set -q argv[1]
        set clone $argv[1]
    end
    if not test -f $clone/esper/plugin.toml
        echo "error: $clone/esper/plugin.toml not found - pass the local clone: esper-update /path/to/noctalia-esper" >&2
        return 1
    end
    set -l manifest $clone/esper/plugin.toml

    # baseline before anything runs: any "brain loaded" line that appears
    # after this point counts as a fresh reload (covers a load triggered by
    # the background source update, not just the disable+enable tail)
    set -l log ~/.cache/noctalia/noctalia.log
    set -l pattern 'brain loaded v'
    set -l before (grep "$pattern" $log 2>/dev/null | wc -l)

    # resolve the directory the shell actually loads the plugin from
    set -l dest ""
    if test -f $localdir/plugin.toml
        # installed as a local-dir plugin: the plugin dir itself is the target
        set dest $localdir
    else
        # git-source install: the shell materializes under
        # materialized/<source>/esper/ (or materialized/esper/ on older
        # layouts) - first match wins
        for candidate in ~/.local/state/noctalia/plugins/materialized/$plugin ~/.local/state/noctalia/plugins/materialized/esper
            if test -d $candidate
                set dest $candidate
                break
            end
        end
    end
    if test -z "$dest"
        echo "error: no installed esper plugin found (neither $localdir nor materialized/$plugin)" >&2
        return 1
    end
    echo "syncing $clone/esper/ -> $dest/ (local files, no network) ..."
    # --exclude daemon/target: local cargo artifacts (GBs), never materialized
    rsync -a --delete --exclude 'daemon/target/' $clone/esper/ $dest/
    # best-effort: advance the git SOURCE's origin/main from the local clone
    # too, so if the shell ever re-materializes from the source on its own it
    # gets the same local content instead of whatever GitHub last had (a
    # spontaneous re-materialize once reverted a hotfix to the stale source)
    set -l srcrepo ~/.local/state/noctalia/plugins/sources/$source/repo
    if test -d $srcrepo
        git -C $srcrepo fetch --quiet $clone +refs/heads/main:refs/remotes/origin/main 2>/dev/null
    end
    if test -f $localdir/plugin.toml
        noctalia msg config-reload
    end

    # expected version is resolved lazily below, after the fresh load line appears

    # drop the pre-0.11.0 id if the shell still has it registered ("unknown
    # plugin" is fine once it is already gone), then force the shell to
    # re-materialize and restart the plugin entries under the new id
    noctalia msg plugins disable me/esper 2>/dev/null
    noctalia msg plugins disable $plugin
    noctalia msg plugins enable $plugin

    set -l svc $dest/service.luau
    if test -f $svc
        set -l n (grep -c runAsync $svc)
        echo "materialized service.luau runAsync count: $n (non-zero would mean a stale pre-PROTOCOL-18 build - since PROTOCOL 18 only daemon.luau's two bootstrap spawns may call runAsync)"
    end

    # wait for the reload to show up: a fresh "brain loaded vX" line in the
    # Noctalia log, version-checked against the manifest just pulled (read
    # lazily after the fresh line appears: the background pull may still be
    # running when the reload starts)
    echo "waiting for esper to report a fresh load ..."
    set -l expected ""
    set -l waits 30
    for i in (seq 1 $waits)
        sleep 1
        set -l now (grep "$pattern" $log 2>/dev/null | wc -l)
        if test "$now" -gt "$before"
            set -l line (grep "$pattern" $log | tail -1 | string trim)
            echo "$line"
            # expected version comes from the local clone's manifest - the exact
            # files rsynced above; fall back to the materialized copy if unreadable
            if test -n "$manifest"; and test -f $manifest
                set expected (sed -n 's/^version[ \t]*=[ \t]*\"\(.*\)\"/\1/p' $manifest | head -1 | string trim)
            end
            if test -z "$expected"
                set -l mat $dest/plugin.toml
                if test -f $mat
                    set expected (sed -n 's/^version[ \t]*=[ \t]*\"\(.*\)\"/\1/p' $mat | head -1 | string trim)
                end
            end
            set -l loaded (string match -r 'v[0-9][0-9.]*' -- $line)
            if test -n "$expected"; and test "$loaded" != "v$expected"
                echo "warning: loaded $loaded but the pulled manifest says v$expected - stale materialized copy?" >&2
                return 1
            end
            # the loopback daemon rides a systemd USER unit that the plugin's
            # boot probe auto-installs (the Settings Daemon section was
            # removed in 1.72.0; the status-strip dot is the only status
            # surface). A daemon problem must NEVER
            # fail the update: this is a plain restart + status line, exit
            # code semantics unchanged. Pre-rename installs still carry
            # esper-sidecar.service until the plugin's install retires it.
            set -l scunit ~/.config/systemd/user/esperd.service
            if not test -f $scunit; and test -f ~/.config/systemd/user/esper-sidecar.service
                set scunit ~/.config/systemd/user/esper-sidecar.service
            end
            if test -f $scunit
                set -l unitname (basename $scunit)
                if systemctl --user restart $unitname 2>/dev/null
                    echo "daemon restarted ($unitname)"
                else
                    echo "warning: daemon restart failed - the boot probe auto-installs/restarts it; check the status dot or journalctl --user -u $unitname" >&2
                end
            end
            echo "esper updated, reloaded and confirmed"
            return 0
        end
    end
    echo "warning: no fresh 'brain loaded v' line after $waits seconds - check $log" >&2
    echo "esper update did NOT confirm; the running plugin may be stale" >&2
    return 1
end
