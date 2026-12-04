# Fish shell function: update the Noctalia esper plugin, hot-reload it, and verify the reload.
# Install once with either:
#   cp esper-update.fish ~/.config/fish/functions/esper-update.fish     (from a clone of this repo)
#   curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-esper/main/esper-update.fish -o ~/.config/fish/functions/esper-update.fish
# Then after every upstream change just run:  esper-update [source-name]
# The function exits 0 only after a fresh "brain loaded v" line appears in the Noctalia log with the expected version; otherwise it warns and exits 1.

function esper-update --description "Pull the latest esper plugin and hot-reload it in Noctalia"
    set -l plugin nikitapz/esper
    set -l localdir ~/.local/share/noctalia/plugins/esper
    set -l source nikitapz
    set -l manifest ""

    # baseline before anything runs: any "brain loaded" line that appears
    # after this point counts as a fresh reload (covers a load triggered by
    # the background source update, not just the disable+enable tail)
    set -l log ~/.cache/noctalia/noctalia.log
    set -l pattern 'brain loaded v'
    set -l before (grep "$pattern" $log 2>/dev/null | wc -l)

    if test -f $localdir/plugin.toml
        # installed as a local-dir plugin: pull the clone, re-read the manifest
        echo "updating local clone $localdir ..."
        git -C $localdir pull
        noctalia msg config-reload
        set manifest $localdir/plugin.toml
    else
        # installed as a git source: update the source (runs in background),
        # optionally pass a different source name as argv[1]
        if set -q argv[1]
            set source $argv[1]
        end
        echo "updating source $source ..."
        noctalia msg plugins update $source
        sleep 2 # the source update runs in the background; give it a moment
        # NOTE: do NOT read esper/plugin.toml from this clone's working tree -
        # the update flow advances its refs without refreshing the worktree,
        # so files there lag arbitrarily behind; the expected version below
        # comes from the fetched git ref instead
    end

    # expected version is resolved lazily below, after the fresh load line appears

    # drop the pre-0.11.0 id if the shell still has it registered ("unknown
    # plugin" is fine once it is already gone), then force the shell to
    # re-materialize and restart the plugin entries under the new id
    noctalia msg plugins disable me/esper 2>/dev/null
    noctalia msg plugins disable $plugin
    noctalia msg plugins enable $plugin

    # git-source installs materialize under materialized/<source>/esper/,
    # local-dir installs under materialized/esper/ - check both, first match wins
    set -l svc ""
    for candidate in ~/.local/state/noctalia/plugins/materialized/$plugin/service.luau ~/.local/state/noctalia/plugins/materialized/esper/service.luau
        if test -f $candidate
            set svc $candidate
            break
        end
    end
    if test -n "$svc"
        set -l n (grep -c runAsync $svc)
        echo "materialized service.luau runAsync count: $n (0 would mean a stale pre-curl build)"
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
            # the fresh line is only emitted by post-export code, so by now the
            # pull has finished. Local-dir installs read their clone's manifest
            # file; git-source installs read the fetched git ref, because the
            # sources clone's working tree is not kept in sync with its refs
            # (on this machine it kept reporting v1.29.3 for days while HEAD
            # and the exported plugin were already at 1.30.x)
            if test -n "$manifest"; and test -f $manifest
                set expected (sed -n 's/^version[ \t]*=[ \t]*"\(.*\)"/\1/p' $manifest | head -1 | string trim)
            else
                set -l repo ~/.local/state/noctalia/plugins/sources/$source/repo
                set expected (git -C $repo show origin/main:esper/plugin.toml 2>/dev/null | sed -n 's/^version[ \t]*=[ \t]*"\(.*\)"/\1/p' | head -1 | string trim)
                if test -z "$expected"
                    set expected (git -C $repo show HEAD:esper/plugin.toml 2>/dev/null | sed -n 's/^version[ \t]*=[ \t]*"\(.*\)"/\1/p' | head -1 | string trim)
                end
            end
            if test -z "$expected"
                set -l mat ~/.local/state/noctalia/plugins/materialized/$plugin/plugin.toml
                if test -f $mat
                    set expected (sed -n 's/^version[ \t]*=[ \t]*"\(.*\)"/\1/p' $mat | head -1 | string trim)
                end
            end
            set -l loaded (string match -r 'v[0-9][0-9.]*' -- $line)
            if test -n "$expected"; and test "$loaded" != "v$expected"
                echo "warning: loaded $loaded but the pulled manifest says v$expected - stale materialized copy?" >&2
                return 1
            end
            # the loopback daemon rides a systemd USER unit that the plugin
            # installs from its settings row. A daemon problem must NEVER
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
                    echo "warning: daemon restart failed - use the panel install button" >&2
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
