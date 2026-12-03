#!/usr/bin/env bash
set -euo pipefail

PKG_CSV="$HOME/Documents/_pacmanpkgs.csv"
CSV_header="package_name,current_version,prev_version,last_updated"

# FUNCTION: check_for_updates()
# Check for updates and additionally see if any affect GPU
check_for_updates() {
    echo ":: Checking For Updates..."

    # detect anything related that may be important to alert on (e.g. on the GPU graphics stack)
    checkupdates | awk '/cachyos|proton|nvidia|amd|wine|xorg|wayland|archlinux|faugus|steam|vulkan|firmware|drm/ {
    if (!found) {
            important = "\033[36m─── INCLUDES THE FOLLOWING ───\033[0m\n";
            found = 1;
        }
        important = important $1 " " $4 "\n";
    }
    END {
        if (NR > 0) {
            printf "Updates Available: %d\n", NR;
            if (found) printf "%s", important;
        } else {
            print "Nothing to upgrade. System is up to date!"
        }
    }'
}

# FUNCTION: check_csvfile_writable()
# Check that the maintaned CSV file exists and can be modified
check_csvfile_writable() {
    if [[ -f "$PKG_CSV" && -w "$PKG_CSV" ]]; then
        return 0
    else
        printf "\e[31mERROR:\e[0m File does not exist or is read-only.\n"
        return 1
    fi
}

# FUNCTION: sync_and_update_csv()
# use pacman -Q as source of truth and update the maintained CSV file accordingly
sync_and_update_csv() {
    local systemListing diff_out

    systemListing=$(pacman -Q)
    diff_out=$(awk -F',' '
        BEGIN { FS = "," }
        NR == FNR {
            if (FNR > 1 && $1 != "") {
                csv_curr[$1] = $2
                csv_prev[$1] = $3
                csv_ts[$1] = $4
            }
            next
        }
        FNR == 1 { FS = "[[:space:]]+"}
        {
            $0 = $0
            pkg = $1
            ver = $2
            if (pkg == "") next
            if (pkg in csv_curr) {
                if (csv_curr[pkg] != ver) {
                    printf "UPG: %s %s %s\n", pkg, ver, csv_curr[pkg]
                } else {
                    printf "%s,%s,%s,%s\n", pkg, csv_curr[pkg], csv_prev[pkg], csv_ts[pkg]
                }
            } else {
                printf "NEW: %s %s\n", pkg, ver
            }
        }
        ' "$PKG_CSV" <(printf '%s\n' "$systemListing")
    )
    if [ -n "${diff_out-}" ]; then
        local new_up_packages=$(awk '/^NEW:/ { printf "%s,%s\n", $2, $3 } /^UPG:/ { printf "%s,%s,%s\n", $2, $3, $4 }' <(echo "$diff_out"))
        if [ -n "${new_up_packages-}" ]; then
            local temp_file timestamp new_line escaped_package

            while IFS= read -r currentline; do
                IFS=',' read -r package new_version old_version <<< "$currentline"
                timestamp=$(pacman -Qi "$package" 2>/dev/null | awk -F': ' '/Install Date/ {print $2}' | xargs -I{} date -d "{}" "+%Y-%m-%d %H:%M:%S")
                new_line="$package,$new_version,${old_version:-},${timestamp:-}"
                # Escape characters that have special meaning in regex
                escaped_package=$(printf '%s\n' "$package" | sed 's/[.[\*^$]/\\&/g; s/+/\\+/g')
                diff_out=$(sed -E "s#^(NEW|UPG):[[:space:]]*$escaped_package([[:space:]]|$).*#$new_line#" <<< "$diff_out")
            done <<< "$new_up_packages"
            # cleanup
            temp_file="${PKG_CSV}.tmp"
            echo "$CSV_header" > $temp_file
            echo "$diff_out" >> $temp_file
            mv "$temp_file" "$PKG_CSV" && echo ":: Updated $PKG_CSV."
        else
            echo "$PKG_CSV already up to date."
        fi
    fi
}

# FUNCTION: check_new_config_clash()
# print a list of config files that have changed and require manual intervention
check_new_config_clash() {
    mapfile -t pacfiles < <(pacdiff -o)
    if ((${#pacfiles[@]})); then
        printf '\n(%d) \e[31mConfiguration file(s) requiring attention:\e[0m\n' "${#pacfiles[@]}"
        printf '  %s\n' "${pacfiles[@]}"
    fi
}

# FUNCTION: print_todays_updates()
# print a list of pkgs updated today (today's current date)
print_todays_updates() {
    local explicit nativenondep diff testing

    testing=$( (grep "$(date +"%Y-%m-%d")" $PKG_CSV | column -s, -t) || true )
    if [ -n "${testing-}" ]; then
        echo "─────────────────────────────────────────────────────────────────────────────────────────────────────────"
        echo "$testing"
        echo "─────────────────────────────────────────────────────────────────────────────────────────────────────────"
    fi
    explicit=$(pacman -Qqe | wc -l)
    nativenondep=$(pacman -Qqent | wc -l)
    echo "$(pacman -Qq | wc -l) packages installed"
    printf "%4s packages explicitly installed (%s are independent)\n" $explicit $nativenondep
    check_new_config_clash
}

# FUNCTION: create_backups()
# Create a backup of cached packages if required
create_backups() {
    local src dst files

    src="/var/cache/pacman/pkg"
    dst="$HOME/Documents/"
    files=("$src"/*)
    if (( ${#files[@]} )); then
        mv -- "${files[@]}" "$dst"/
    else
        echo "No files to move in $src"
    fi
}

# FUNCTION: check_cachyosmirrors()
# Check the CachyOS mirrors API for partial or error status against top 10 mirror list in system
check_cachyosmirrors() {
    local mirrorsAPI systemMirrorsListing jsonExtract

    mirrorsAPI="https://packages.cachyos.org/api/v1/mirrors"
    jsonExtract=$(curl -s "$mirrorsAPI" | jq -r '.mirrors[] | .overall_status + "\t\t" + .url')
    if [ -n "${jsonExtract}" ]; then
        systemMirrorsListing=$(awk -F' = ' '/^Server/ {sub(/\/repo\/.*/, "/repo/", $2); print $2; count++; if (count == 10) exit}' /etc/pacman.d/cachyos-mirrorlist)
        grep -F -f <(echo "$systemMirrorsListing") <<< "$jsonExtract"
    else
        printf "\e[31mERROR:\e[0m Unable to extract or parse json.\n"
    fi
}

# FUNCTION: get_lastsync_cachyosmirrors()
# Use the top 5 mirrors and check the last updated timestamp for znver4 repos
get_lastsync_cachyosmirrors() {
    local mirrorsAPI systemMirrorsListing jsonExtract

    mirrorsAPI="https://packages.cachyos.org/api/v1/mirrors"
    # only get healthy mirrors
    jsonExtract=$(curl -s "$mirrorsAPI" |
        jq -r '
        .mirrors[]
        | select(.overall_status == "healthy")
        | . as $mirror
        | [$mirror.checks[]
            | select((.path | contains("-v3") or contains("-v4")) | not)
            | " \t\(.last_updated | fromdate | localtime | strftime("%d-%m-%Y %H:%M:%S"))\t\(.path)"
            ] as $lines
        | select($lines | length > 0)
        | "\($mirror.url)\n\($lines | join("\n"))"
        '
    )
    if [ -n "${jsonExtract-}" ]; then
        systemMirrorsListing=$(awk -F' = ' '/^Server/ {sub(/\/repo\/.*/, "/repo/", $2); print $2; count++; if (count == 5) exit}' /etc/pacman.d/cachyos-mirrorlist)
        grep -F -A 4 --no-group-separator -f <(echo "$systemMirrorsListing") <<< "$jsonExtract"
    else
        printf "\e[31mERROR:\e[0m Unable to extract or parse json.\n"
    fi
}

# FUNCTION: print_usage()
# Print a list of accepted cmd line arguement options
print_usage() {
    cat << EOF
    Usage: $0 [-b] [-c] [-m] [-p] [-u]
    -b   Create a back up of all cached packages into Documents folder
    -c   Check for new updates
    -m   Check CachyOS mirrors for healthy status (use -M instead for last sync of repos)
    -p   List all pkgs upgraded today
    -u   Update the CSV file for pkgs upgraded today
    NOTE: To view the CSV file use
    'column -s, -t Documents/_pacmanpkgs.csv | less'
EOF
}


# MAIN
# script starts here:
main() {
    do_checkupdate=false
    do_backups=false
    do_upgraded_packages=false
    do_print_todays=false
    do_cachy_mirror_check=false
    do_cachy_mirror_lastupdated=false

    # Parse options
    while getopts ":cbmMpu" opt; do
        case $opt in
            c) do_checkupdate=true ;;
            b) do_backups=true ;;
            m) do_cachy_mirror_check=true ;;
            M) do_cachy_mirror_lastupdated=true ;;
            p) do_print_todays=true ;;
            u) do_upgraded_packages=true ;;
            \?) echo "Invalid option: -$OPTARG" >&2; exit 1 ;;
        esac
    done

    # Execute requested options
    $do_checkupdate && check_for_updates
    $do_upgraded_packages && check_csvfile_writable && sync_and_update_csv
    $do_print_todays && check_csvfile_writable && print_todays_updates
    $do_cachy_mirror_check && check_cachyosmirrors
    $do_cachy_mirror_lastupdated && get_lastsync_cachyosmirrors

    # If no flags provided, show usage
    if ! $do_backups && ! $do_checkupdate && ! $do_upgraded_packages && ! $do_print_todays && ! $$do_cachy_mirror_check && ! $do_cachy_mirror_lastupdated; then
        print_usage
    fi
}
main "$@"
