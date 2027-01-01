#!/usr/bin/env fish

set clear_ccache 0
for arg in $argv
    switch "$arg"
        case --ccache --all
            set clear_ccache 1
        case '*'
            echo "Unknown argument: $arg" >&2
            exit 2
    end
end

cd (dirname (realpath (status filename))); or exit $status
rm -rf build build-ycsb compile_commands.json \
    .cxlkv/{build_state,thirdparty_build,experiment_config_dump,e2e,latency_sim_checker,tmp}; or exit $status
if test $clear_ccache = 1
    rm -rf .cxlkv/ccache; or exit $status
end
echo "Kept image/root.img and experiment archives."
