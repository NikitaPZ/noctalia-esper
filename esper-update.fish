# Fish shell function: update the Noctalia esper plugin and hot-reload it.
# Install once with either:
#   cp esper-update.fish ~/.config/fish/functions/esper-update.fish     (from a clone of this repo)
#   curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-esper/main/esper-update.fish -o ~/.config/fish/functions/esper-update.fish
# Then after every upstream change just run:  esper-update [source-name]

function esper-update --description "Pull the latest esper plugin and hot-reload it in Noctalia"
    set -l plugin nikitapz/esper
    set -l localdir ~/.local/share/noctalia/plugins/esper

    if test -f $localdir/plugin.toml
        # installed as a local-dir plugin: pull the clone, re-read the manifest
        echo "updating local clone $localdir ..."
        git -C $localdir pull
        noctalia msg config-reload
    else
        # installed as a git source: update the source (runs in background),
        # optionally pass a different source name as argv[1]
        set -l source nikitapz
        if set -q argv[1]
            set source $argv[1]
        end
        echo "updating source $source ..."
        noctalia msg plugins update $source
        sleep 2 # the source update runs in the background; give it a moment
    end

    # drop the pre-0.11.0 id if the shell still has it registered ("unknown
    # plugin" is fine once it is already gone), then force the shell to
    # re-materialize and restart the plugin entries under the new id
    noctalia msg plugins disable me/esper 2>/dev/null
    noctalia msg plugins disable $plugin
    noctalia msg plugins enable $plugin

    set -l svc ~/.local/state/noctalia/plugins/materialized/esper/service.luau
    if test -f $svc
        set -l n (grep -c runAsync $svc)
        echo "materialized service.luau runAsync count: $n (0 would mean a stale pre-curl build)"
    end
    echo "esper updated and reloaded"
end
