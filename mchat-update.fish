# Fish shell function: update the Noctalia mistral-chat plugin and hot-reload it.
# Install once with either:
#   cp mchat-update.fish ~/.config/fish/functions/mchat-update.fish     (from a clone of this repo)
#   curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-mistral-chat/main/mchat-update.fish -o ~/.config/fish/functions/mchat-update.fish
# Then after every upstream change just run:  mchat-update [source-name]

function mchat-update --description "Pull the latest mistral-chat plugin and hot-reload it in Noctalia"
    set -l plugin me/mistral-chat
    set -l localdir ~/.local/share/noctalia/plugins/mistral-chat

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

    # force the shell to re-materialize and restart the plugin entries
    noctalia msg plugins disable $plugin
    noctalia msg plugins enable $plugin

    set -l svc ~/.local/state/noctalia/plugins/materialized/mistral-chat/service.luau
    if test -f $svc
        set -l n (grep -c runAsync $svc)
        echo "materialized service.luau runAsync count: $n (0 would mean a stale pre-curl build)"
    end
    echo "mistral-chat updated and reloaded"
end
