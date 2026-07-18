#!/usr/bin/env bash
#
# qga-wp-manager.sh - bezbedno WordPress odrzavanje preko QEMU Guest Agenta.
# Pokretanje bez argumenata otvara interaktivni meni. Podrazumevani profil je
# wp2shell. Sve izmene zahtevaju jasnu potvrdu neposredno pre izvrsavanja.
#
# Ugradjeni izvori mogu se pregledati komandom:
#   qga-wp-manager.sh extract-sources --output-dir DIREKTORIJUM

set -u
umask 077
export LC_ALL=C

manager_version='1.1.0'
manager_self="${BASH_SOURCE[0]}"
manager_command="${1:-menu}"
if (($# > 0)); then shift; fi

manager_profile='wp2shell'
manager_uri="${QGA_WP_LIBVIRT_URI:-qemu:///system}"
manager_inventory=''
manager_audit=''
manager_output_dir="$PWD"
manager_confirm=''

usage() {
    cat <<'USAGE'
QGA WordPress Manager 1.1.0

Preporuceno:
  Pokreni bez argumenata za interaktivni meni:
  ./qga-wp-manager.sh

Napredna automatizacija:
  qga-wp-manager.sh host-check [opcije]
  qga-wp-manager.sh inventory [opcije]
  qga-wp-manager.sh audit --inventory FAJL [--profile wp2shell|minor]
  qga-wp-manager.sh dry-run --audit FAJL [--profile wp2shell|minor]
  qga-wp-manager.sh check [--profile wp2shell|minor]
  qga-wp-manager.sh prepare --audit FAJL --confirm PREPARE
  qga-wp-manager.sh apply --audit FAJL --confirm APPLY
  qga-wp-manager.sh extract-sources --output-dir DIREKTORIJUM

Komande:
  host-check      Read-only provera host zavisnosti, VM stanja i QGA dostupnosti.
  inventory       Read-only inventar domena iz cPanel/Plesk/Vesta/nginx/Apache.
  audit           Read-only otkrivanje WordPress root-ova i verzija.
  dry-run         WP-CLI preflight bez WordPress izmena.
  check           Ceo read-only tok: inventory + audit + dry-run.
  prepare         GPG-proverena instalacija WP-CLI-ja gde nedostaje; bez WP update-a.
  apply           DB backup pa minor update na istoj release grani.
  extract-sources Izdvaja tri ugradjena, citljiva modula radi revizije.

Opcije:
  --profile NAME      wp2shell (podrazumevano) ili minor.
  --uri URI           libvirt URI; podrazumevano qemu:///system.
  --inventory FAJL    TSV iz komande inventory.
  --audit FAJL        TSV iz komande audit.
  --output-dir DIR    Postojeci direktorijum za izvestaje.
  --confirm TOKEN     PREPARE ili APPLY za komande koje menjaju goste.
  -h, --help          Pomoc.

Bezbednosna pravila:
  * host-check, inventory i audit su read-only;
  * dry-run/check ne menjaju core ni DB semu, ali WP-CLI moze osveziti cache/transiente;
  * prepare instalira samo zvanicni, GPG-provereni WP-CLI;
  * apply radi kao Unix vlasnik sajta, pravi DB backup pre svakog update-a;
  * koristi samo wp core update --minor i proverava da grana nije promenjena;
  * neuspesna provera, backup ili nepoznat owner izazivaju preskakanje stavke;
  * skripta nikada ne radi chmod/chown nad WordPress stablom.
USAGE
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 2
}

absolute_existing_file() {
    local value="$1"
    local dir
    local base
    [[ -f "$value" ]] || return 1
    dir="$(cd -P -- "$(dirname -- "$value")" && pwd)" || return 1
    base="$(basename -- "$value")"
    printf '%s/%s\n' "$dir" "$base"
}

while (($# > 0)); do
    case "$1" in
        --profile)
            (($# >= 2)) || die '--profile zahteva vrednost.'
            manager_profile="$2"
            shift 2
            ;;
        --uri)
            (($# >= 2)) || die '--uri zahteva vrednost.'
            manager_uri="$2"
            shift 2
            ;;
        --inventory)
            (($# >= 2)) || die '--inventory zahteva fajl.'
            manager_inventory="$2"
            shift 2
            ;;
        --audit)
            (($# >= 2)) || die '--audit zahteva fajl.'
            manager_audit="$2"
            shift 2
            ;;
        --output-dir)
            (($# >= 2)) || die '--output-dir zahteva direktorijum.'
            manager_output_dir="$2"
            shift 2
            ;;
        --confirm)
            (($# >= 2)) || die '--confirm zahteva token.'
            manager_confirm="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Nepoznata opcija: $1"
            ;;
    esac
done

[[ "$manager_profile" == 'wp2shell' || "$manager_profile" == 'minor' ]] ||
    die '--profile mora biti wp2shell ili minor.'
[[ -d "$manager_output_dir" && -w "$manager_output_dir" ]] ||
    die "Output direktorijum ne postoji ili nije upisiv: $manager_output_dir"
manager_output_dir="$(cd -P -- "$manager_output_dir" && pwd)"

manager_temp="$(mktemp -d /tmp/qga-wp-manager.XXXXXX)" ||
    die 'mktemp nije uspeo.'
cleanup_manager() {
    case "$manager_temp" in
        /tmp/qga-wp-manager.??????)
            rm -f --                 "$manager_temp/domain-inventory.sh"                 "$manager_temp/wordpress-audit.sh"                 "$manager_temp/wp-minor-update.sh"
            rmdir -- "$manager_temp" 2>/dev/null || true
            ;;
    esac
}
trap cleanup_manager EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

extract_payload() {
    local marker="$1"
    local destination="$2"
    awk -v start="__QGA_WP_${marker}_BEGIN__"         -v finish="__QGA_WP_${marker}_END__" '
        $0 == start {copy=1; next}
        $0 == finish {exit}
        copy {print}
    ' "$manager_self" >"$destination"
    [[ -s "$destination" ]] || die "Ugradjeni modul nije pronadjen: $marker"
    chmod 0700 "$destination"
}

extract_runtime_modules() {
    extract_payload INVENTORY "$manager_temp/domain-inventory.sh"
    extract_payload AUDIT "$manager_temp/wordpress-audit.sh"
    extract_payload UPDATE "$manager_temp/wp-minor-update.sh"
    bash -n "$manager_temp/domain-inventory.sh"
    bash -n "$manager_temp/wordpress-audit.sh"
    bash -n "$manager_temp/wp-minor-update.sh"
}

check_host_dependencies() {
    local missing=0
    local command_name
    for command_name in virsh jq base64 awk sort cut mktemp tee bash; do
        if command -v "$command_name" >/dev/null 2>&1; then
            printf 'OK   host command: %s\n' "$command_name"
        else
            printf 'FAIL host command: %s\n' "$command_name"
            missing=1
        fi
    done
    return "$missing"
}

host_check() {
    local dependency_rc=0
    local vm
    local state
    check_host_dependencies || dependency_rc=1
    command -v virsh >/dev/null 2>&1 || return 1

    printf '\n%-32s %-18s %s\n' VM STATE QGA
    while IFS= read -r vm; do
        [[ -n "$vm" ]] || continue
        state="$(virsh --connect "$manager_uri" domstate "$vm" 2>/dev/null || printf UNKNOWN)"
        if [[ "$state" == 'running' ]] &&
           virsh --connect "$manager_uri" qemu-agent-command --timeout 5              "$vm" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
            printf '%-32s %-18s %s\n' "$vm" "$state" OK
        else
            printf '%-32s %-18s %s\n' "$vm" "$state" UNAVAILABLE
        fi
    done < <(virsh --connect "$manager_uri" list --all --name)
    return "$dependency_rc"
}

run_inventory() {
    (
        cd -- "$manager_output_dir" || exit 1
        INVENTORY_LIBVIRT_URI="$manager_uri"             "$manager_temp/domain-inventory.sh"
    )
}

run_audit() {
    local inventory_abs
    inventory_abs="$(absolute_existing_file "$manager_inventory")" ||
        die "Inventory fajl ne postoji: $manager_inventory"
    (
        cd -- "$manager_output_dir" || exit 1
        AUDIT_LIBVIRT_URI="$manager_uri" AUDIT_PROFILE="$manager_profile"             "$manager_temp/wordpress-audit.sh" "$inventory_abs"
    )
}

run_update_mode() {
    local mode="$1"
    local audit_abs
    audit_abs="$(absolute_existing_file "$manager_audit")" ||
        die "Audit fajl ne postoji: $manager_audit"
    (
        cd -- "$manager_output_dir" || exit 1
        WP_UPDATE_LIBVIRT_URI="$manager_uri" WP_UPDATE_PROFILE="$manager_profile"             "$manager_temp/wp-minor-update.sh" "$audit_abs" "$mode"
    )
}

run_full_check() {
    local inventory_output
    local audit_output
    local inventory_file
    local audit_file
    local rc

    inventory_output="$(run_inventory)"
    rc=$?
    printf '%s\n' "$inventory_output"
    ((rc == 0)) || return "$rc"
    inventory_file="$(awk -F ': ' '$1 == "Detaljan izvestaj" {print $2}' <<<"$inventory_output" | tail -n 1)"
    [[ -n "$inventory_file" ]] || die 'Nije moguce pronaci inventory izlaz.'
    manager_inventory="$manager_output_dir/$inventory_file"

    audit_output="$(run_audit)"
    rc=$?
    printf '%s\n' "$audit_output"
    ((rc == 0)) || return "$rc"
    audit_file="$(awk -F ': ' '$1 == "WordPress izvestaj" {print $2}' <<<"$audit_output" | tail -n 1)"
    [[ -n "$audit_file" ]] || die 'Nije moguce pronaci audit izlaz.'
    manager_audit="$manager_output_dir/$audit_file"

    run_update_mode ''
}

extract_sources_for_review() {
    local destination="$manager_output_dir"
    local name
    extract_runtime_modules
    for name in domain-inventory wordpress-audit wp-minor-update; do
        [[ ! -e "$destination/${name}.sh" ]] ||
            die "Odbijam prepisivanje: $destination/${name}.sh"
    done
    install -m 0700 "$manager_temp/domain-inventory.sh" "$destination/domain-inventory.sh"
    install -m 0700 "$manager_temp/wordpress-audit.sh" "$destination/wordpress-audit.sh"
    install -m 0700 "$manager_temp/wp-minor-update.sh" "$destination/wp-minor-update.sh"
    printf 'Izvori izdvojeni u: %s\n' "$destination"
}

menu_pause() {
    printf '\nPritisni Enter za povratak u meni...'
    IFS= read -r _ || true
}

menu_banner() {
    if [[ -t 1 && -n "${TERM:-}" && "$TERM" != 'dumb' ]]; then
        clear 2>/dev/null || true
    fi
    cat <<MENU
============================================================
 QGA WordPress Manager ${manager_version}
============================================================
 Libvirt URI : ${manager_uri}
 Profil      : ${manager_profile}
 Izvestaji   : ${manager_output_dir}

  1) Proveri hypervisor, zavisnosti i QEMU Guest Agent
  2) Kompletna bezbedna provera - wp2shell profil (preporuceno)
  3) Kompletna provera svih minor update-a
  4) Napravi samo inventar domena
  5) Pronadji i analiziraj WordPress instalacije
  6) Dry-run / preflight nad postojecim audit TSV-om
  7) Pripremi WP-CLI gde nedostaje
  8) Primeni minor update uz DB backup
  9) Promeni URI, profil ili direktorijum izvestaja
 10) Izdvoji ugradjene module radi revizije
  0) Izlaz
MENU
}

menu_choose_profile() {
    local choice
    printf '\nIzaberi profil:\n'
    printf '  1) wp2shell - samo poznati pogodjeni opseg [podrazumevano]\n'
    printf '  2) minor    - sve WordPress instalacije, ista major.minor grana\n'
    printf 'Izbor [1]: '
    IFS= read -r choice || return 1
    case "${choice:-1}" in
        1) manager_profile='wp2shell' ;;
        2) manager_profile='minor' ;;
        *) printf 'Nevazeci izbor.\n' >&2; return 1 ;;
    esac
}

menu_latest_file() {
    local pattern="$1"
    local candidate
    local latest=''
    local nullglob_was_set=0

    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    for candidate in "$manager_output_dir"/$pattern; do
        [[ -f "$candidate" ]] || continue
        if [[ -z "$latest" || "$candidate" -nt "$latest" ]]; then
            latest="$candidate"
        fi
    done
    ((nullglob_was_set == 1)) || shopt -u nullglob
    printf '%s\n' "$latest"
}

menu_prompt_file() {
    local label="$1"
    local pattern="$2"
    local latest
    local selected

    latest="$(menu_latest_file "$pattern")"
    printf '\n%s\n' "$label" >&2
    if [[ -n "$latest" ]]; then
        printf 'Najnoviji pronadjeni fajl: %s\n' "$latest" >&2
        printf 'Enter prihvata najnoviji, ili unesi drugu putanju: ' >&2
    else
        printf 'Unesi putanju: ' >&2
    fi
    IFS= read -r selected || return 1
    selected="${selected:-$latest}"
    if [[ -z "$selected" || ! -f "$selected" ]]; then
        printf 'Fajl ne postoji.\n' >&2
        return 1
    fi
    printf '%s\n' "$selected"
}

menu_show_result() {
    local rc="$1"
    if ((rc == 0)); then
        printf '\nZAVRSENO: sve obradjene stavke su prosle.\n'
    else
        printf '\nZAVRSENO SA STATUSOM %s: pregledaj TSV rezime i kompletan LOG.\n' "$rc"
        printf 'Nenulti status cesto znaci da je jedna stavka bezbedno preskocena.\n'
    fi
}

menu_settings() {
    local value
    local answer

    printf '\nLibvirt URI [%s]: ' "$manager_uri"
    IFS= read -r value || return 1
    [[ -z "$value" ]] || manager_uri="$value"

    menu_choose_profile || return 1

    printf '\nDirektorijum za izvestaje [%s]: ' "$manager_output_dir"
    IFS= read -r value || return 1
    value="${value:-$manager_output_dir}"
    if [[ ! -d "$value" ]]; then
        printf 'Direktorijum ne postoji. Napravi ga sa mode 0700? [y/N]: '
        IFS= read -r answer || return 1
        if [[ "$answer" == 'y' || "$answer" == 'Y' ]]; then
            mkdir -m 0700 -p -- "$value" || return 1
        else
            return 1
        fi
    fi
    [[ -w "$value" ]] || { printf 'Direktorijum nije upisiv.\n' >&2; return 1; }
    manager_output_dir="$(cd -P -- "$value" && pwd)"
}

interactive_menu() {
    local choice
    local rc
    local selected
    local confirmation

    extract_runtime_modules
    while true; do
        menu_banner
        printf '\nIzbor: '
        IFS= read -r choice || return 0
        case "$choice" in
            1)
                host_check; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            2|3)
                if [[ "$choice" == '2' ]]; then
                    manager_profile='wp2shell'
                else
                    manager_profile='minor'
                fi
                printf '\nPokrecem inventory + audit + dry-run sa profilom %s.\n' "$manager_profile"
                run_full_check; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            4)
                run_inventory; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            5)
                menu_choose_profile || { menu_pause; continue; }
                selected="$(menu_prompt_file 'Izaberi domain-inventory TSV.' 'domain-inventory-*.tsv')" || {
                    menu_pause; continue;
                }
                manager_inventory="$selected"
                run_audit; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            6)
                menu_choose_profile || { menu_pause; continue; }
                selected="$(menu_prompt_file 'Izaberi wordpress-audit TSV.' 'wordpress-audit-*.tsv')" || {
                    menu_pause; continue;
                }
                manager_audit="$selected"
                run_update_mode ''; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            7)
                menu_choose_profile || { menu_pause; continue; }
                selected="$(menu_prompt_file 'Izaberi audit TSV koriscen za pripremu.' 'wordpress-audit-*.tsv')" || {
                    menu_pause; continue;
                }
                manager_audit="$selected"
                printf '\nPREPARE moze instalirati /usr/local/bin/wp u gostima.\n'
                printf 'WordPress core i DB sema se ne azuriraju.\n'
                printf 'Za nastavak ukucaj tacno PREPARE: '
                IFS= read -r confirmation || confirmation=''
                if [[ "$confirmation" != 'PREPARE' ]]; then
                    printf 'Otkazano.\n'
                    menu_pause
                    continue
                fi
                run_update_mode '--prepare'; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            8)
                menu_choose_profile || { menu_pause; continue; }
                selected="$(menu_prompt_file 'Izaberi provereni wordpress-audit TSV.' 'wordpress-audit-*.tsv')" || {
                    menu_pause; continue;
                }
                manager_audit="$selected"
                printf '\nUPOZORENJE: APPLY menja WordPress core i moze azurirati prevode.\n'
                printf 'Pre svakog update-a pravi SQL backup; ne pravi backup core fajlova.\n'
                printf 'Neuspesne instalacije se fail-closed preskacu, ostale nastavljaju.\n'
                printf 'Za nastavak ukucaj tacno APPLY: '
                IFS= read -r confirmation || confirmation=''
                if [[ "$confirmation" != 'APPLY' ]]; then
                    printf 'Otkazano.\n'
                    menu_pause
                    continue
                fi
                run_update_mode '--apply'; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            9)
                menu_settings || true
                menu_pause
                ;;
            10)
                extract_sources_for_review; rc=$?
                menu_show_result "$rc"
                menu_pause
                ;;
            0|q|Q)
                printf 'Izlaz.\n'
                return 0
                ;;
            *)
                printf 'Nepoznat izbor.\n' >&2
                menu_pause
                ;;
        esac
    done
}

case "$manager_command" in
    menu)
        interactive_menu
        exit $?
        ;;
    help|-h|--help)
        usage
        exit 0
        ;;
    version|--version)
        printf '%s\n' "$manager_version"
        exit 0
        ;;
    host-check)
        host_check
        exit $?
        ;;
    inventory)
        extract_runtime_modules
        run_inventory
        exit $?
        ;;
    audit)
        [[ -n "$manager_inventory" ]] || die 'audit zahteva --inventory FAJL.'
        extract_runtime_modules
        run_audit
        exit $?
        ;;
    dry-run)
        [[ -n "$manager_audit" ]] || die 'dry-run zahteva --audit FAJL.'
        extract_runtime_modules
        run_update_mode ''
        exit $?
        ;;
    check)
        extract_runtime_modules
        run_full_check
        exit $?
        ;;
    prepare)
        [[ -n "$manager_audit" ]] || die 'prepare zahteva --audit FAJL.'
        [[ "$manager_confirm" == 'PREPARE' ]] ||
            die 'prepare zahteva tacno: --confirm PREPARE'
        extract_runtime_modules
        run_update_mode '--prepare'
        exit $?
        ;;
    apply)
        [[ -n "$manager_audit" ]] || die 'apply zahteva --audit FAJL.'
        [[ "$manager_confirm" == 'APPLY' ]] ||
            die 'apply zahteva tacno: --confirm APPLY'
        extract_runtime_modules
        run_update_mode '--apply'
        exit $?
        ;;
    extract-sources)
        extract_sources_for_review
        exit $?
        ;;
    *)
        die "Nepoznata komanda: $manager_command"
        ;;
esac

exit 0

__QGA_WP_INVENTORY_BEGIN__
#!/usr/bin/env bash

# Read-only inventar web domena preko QEMU Guest Agenta.
# Ne pokrece mrezno skeniranje, restart/reload niti izmene konfiguracije.

set -u
umask 077
export LC_ALL=C

inventory_uri="${INVENTORY_LIBVIRT_URI:-qemu:///system}"
inventory_stamp="$(date '+%Y%m%d-%H%M%S')"
inventory_report="domain-inventory-${inventory_stamp}.tsv"
inventory_domains="domains-${inventory_stamp}.txt"
inventory_tmp="$(mktemp /tmp/qga-domain-inventory.XXXXXX)"

cleanup_inventory() {
    rm -f -- "$inventory_tmp"
}
trap cleanup_inventory EXIT HUP INT TERM

for inventory_command in virsh jq base64 awk sort cut mktemp; do
    if ! command -v "$inventory_command" >/dev/null 2>&1; then
        printf 'Nedostaje potrebna host komanda: %s\n' "$inventory_command" >&2
        exit 1
    fi
done

# Pokrece samo zadatu apsolutnu putanju u gostu.
# GNU timeout ogranicava svaku inventarnu komandu na oko 17 sekundi.
qga_exec() {
    local inventory_vm="$1"
    local inventory_executable="$2"
    local inventory_arg
    local inventory_args='[]'
    local inventory_request
    local inventory_response
    local inventory_status
    local inventory_pid
    local inventory_rc
    local inventory_iteration

    shift 2

    for inventory_arg in "$@"; do
        inventory_args="$(
            jq -cn \
                --argjson current "$inventory_args" \
                --arg value "$inventory_arg" \
                '$current + [$value]'
        )"
    done

    inventory_args="$(
        jq -cn \
            --argjson supplied "$inventory_args" \
            --arg executable "$inventory_executable" \
            '[
                "--signal=TERM",
                "--kill-after=2s",
                "15s",
                $executable
            ] + $supplied'
    )"

    inventory_request="$(
        jq -cn --argjson args "$inventory_args" '
        {
            execute: "guest-exec",
            arguments: {
                path: "/usr/bin/timeout",
                arg: $args,
                "capture-output": true
            }
        }'
    )"

    inventory_response="$(
        virsh --connect "$inventory_uri" \
            qemu-agent-command \
            --timeout 5 \
            "$inventory_vm" \
            "$inventory_request" 2>/dev/null
    )" || return 1

    inventory_pid="$(
        jq -er '.return.pid' <<<"$inventory_response" 2>/dev/null
    )" || return 1

    for ((inventory_iteration = 0; inventory_iteration < 100; inventory_iteration++)); do
        inventory_request="$(
            jq -cn --argjson pid "$inventory_pid" '
            {
                execute: "guest-exec-status",
                arguments: {pid: $pid}
            }'
        )"

        inventory_status="$(
            virsh --connect "$inventory_uri" \
                qemu-agent-command \
                --timeout 5 \
                "$inventory_vm" \
                "$inventory_request" 2>/dev/null
        )" || return 1

        if jq -e '.return.exited == true' \
            <<<"$inventory_status" >/dev/null 2>&1; then

            jq -r '.return["out-data"] // empty' \
                <<<"$inventory_status" |
                base64 --decode 2>/dev/null || true

            jq -r '.return["err-data"] // empty' \
                <<<"$inventory_status" |
                base64 --decode 2>/dev/null || true

            inventory_rc="$(
                jq -r '.return.exitcode // 1' <<<"$inventory_status"
            )"

            if [[ "$inventory_rc" =~ ^[0-9]+$ ]] &&
               ((inventory_rc >= 0 && inventory_rc <= 255)); then
                return "$inventory_rc"
            fi

            return 1
        fi

        sleep 0.2
    done

    return 124
}

record_domains() {
    local inventory_vm="$1"
    local inventory_source="$2"
    local inventory_candidate

    while IFS= read -r inventory_candidate; do
        inventory_candidate="${inventory_candidate//$'\r'/}"
        inventory_candidate="${inventory_candidate#"${inventory_candidate%%[![:space:]]*}"}"
        inventory_candidate="${inventory_candidate%"${inventory_candidate##*[![:space:]]}"}"
        inventory_candidate="${inventory_candidate%;}"
        inventory_candidate="${inventory_candidate%.}"
        inventory_candidate="${inventory_candidate,,}"

        # Odbaci IPv4-oblik, ukljucujuci nevazece numericke varijante.
        if [[ "$inventory_candidate" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            continue
        fi

        # Odbaci regex vrednosti, "_", promenljive i putanje.
        if [[ "$inventory_candidate" =~ ^(\*\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
            printf '%s\t%s\t%s\n' \
                "$inventory_vm" \
                "$inventory_source" \
                "$inventory_candidate" >>"$inventory_tmp"
        fi
    done
}

mapfile -t inventory_vms < <(
    virsh --connect "$inventory_uri" list --name
)

if ((${#inventory_vms[@]} == 0)); then
    printf 'Nema aktivnih libvirt gostiju na %s\n' "$inventory_uri" >&2
    exit 1
fi

for inventory_vm in "${inventory_vms[@]}"; do
    [[ -n "$inventory_vm" ]] || continue

    printf 'Proveravam VM: %s\n' "$inventory_vm" >&2

    if ! virsh --connect "$inventory_uri" \
        qemu-agent-command \
        --timeout 5 \
        "$inventory_vm" \
        '{"execute":"guest-ping"}' >/dev/null 2>&1; then
        printf '  Preskacem: Guest Agent nije dostupan.\n' >&2
        continue
    fi

    # cPanel/WHM: zvanicni read-only API za sve domene.
    inventory_raw="$(
        qga_exec \
            "$inventory_vm" \
            /usr/local/cpanel/bin/whmapi1 \
            --output=json \
            get_domain_info 2>/dev/null || true
    )"

    jq -r '.. | objects | .domain? // empty' \
        <<<"$inventory_raw" 2>/dev/null |
        record_domains "$inventory_vm" "cpanel"

    # Plesk: sajtovi i zasebno subdomeni.
    inventory_raw="$(
        qga_exec \
            "$inventory_vm" \
            /usr/sbin/plesk \
            bin site --list 2>/dev/null || true
    )"
    record_domains "$inventory_vm" "plesk-site" <<<"$inventory_raw"

    inventory_raw="$(
        qga_exec \
            "$inventory_vm" \
            /usr/sbin/plesk \
            bin subdomain --list 2>/dev/null || true
    )"
    record_domains "$inventory_vm" "plesk-subdomain" <<<"$inventory_raw"

    # myVesta/VestaCP: svi korisnici, glavni domeni i aliasi.
    # shellcheck disable=SC2016
    inventory_raw="$(
        qga_exec "$inventory_vm" /bin/sh -c '
            /usr/local/vesta/bin/v-list-users plain 2>/dev/null |
            /usr/bin/cut -f1 |
            while IFS= read -r inventory_user; do
                /usr/local/vesta/bin/v-list-web-domains \
                    "$inventory_user" plain 2>/dev/null |
                /usr/bin/awk -F "\t" '"'"'
                    {
                        print $1
                        count = split($7, aliases, /[[:space:]]+/)
                        for (i = 1; i <= count; i++) {
                            if (aliases[i] != "") print aliases[i]
                        }
                    }
                '"'"'
            done
        ' 2>/dev/null || true
    )"
    record_domains "$inventory_vm" "myvesta" <<<"$inventory_raw"

    # nginx fallback: -T testira i ispisuje ucitanu konfiguraciju.
    inventory_raw="$(
        qga_exec "$inventory_vm" /usr/sbin/nginx -T 2>/dev/null || true
    )"

    inventory_parsed="$(
        awk '
            $1 == "server_name" {
                for (i = 2; i <= NF; i++) {
                    gsub(/;/, "", $i)
                    print $i
                }
            }
        ' <<<"$inventory_raw"
    )"
    record_domains "$inventory_vm" "nginx" <<<"$inventory_parsed"

    # Apache Debian, genericka/RHEL i cPanel EasyApache putanja.
    inventory_raw="$(
        qga_exec "$inventory_vm" /usr/sbin/apache2ctl -S 2>/dev/null || true
    )"
    inventory_raw+=$'\n'"$(
        qga_exec "$inventory_vm" /usr/sbin/apachectl -S 2>/dev/null || true
    )"
    inventory_raw+=$'\n'"$(
        qga_exec \
            "$inventory_vm" \
            /usr/local/apache/bin/apachectl \
            -S 2>/dev/null || true
    )"

    inventory_parsed="$(
        awk '
            {
                for (i = 1; i <= NF; i++) {
                    if ($i == "namevhost" || $i == "alias") {
                        print $(i + 1)
                    }
                    if ($i == "server" && i > 1 && $(i - 1) == "default") {
                        print $(i + 1)
                    }
                }
            }
        ' <<<"$inventory_raw"
    )"
    record_domains "$inventory_vm" "apache" <<<"$inventory_parsed"
done

if [[ ! -s "$inventory_tmp" ]]; then
    printf 'Nijedan domen nije pronadjen.\n' >&2
    exit 1
fi

# noclobber sprecava prepisivanje vec postojecih izvestaja.
(
    set -o noclobber
    {
        printf 'vm\tsource\tdomain\n'
        sort -u -t $'\t' -k3,3 -k1,1 -k2,2 "$inventory_tmp"
    } >"$inventory_report"
) || {
    printf 'Ne mogu bezbedno da napravim %s\n' "$inventory_report" >&2
    exit 1
}

(
    set -o noclobber
    cut -f3 "$inventory_tmp" | sort -u >"$inventory_domains"
) || {
    printf 'Ne mogu bezbedno da napravim %s\n' "$inventory_domains" >&2
    exit 1
}

printf 'Detaljan izvestaj: %s\n' "$inventory_report"
printf 'Jedinstveni domeni: %s\n' "$inventory_domains"
__QGA_WP_INVENTORY_END__
__QGA_WP_AUDIT_BEGIN__
#!/usr/bin/env bash

# Read-only lokalna provera WordPress verzija kroz QEMU Guest Agent.
# Ne izvrsava PHP, ne salje HTTP zahteve i ne pokusava eksploataciju.

set -u
umask 077
export LC_ALL=C

audit_inventory="${1:-}"
audit_uri="${AUDIT_LIBVIRT_URI:-qemu:///system}"
audit_profile="${AUDIT_PROFILE:-wp2shell}"
audit_stamp="$(date '+%Y%m%d-%H%M%S')"
audit_report="wordpress-audit-${audit_stamp}.tsv"
audit_affected="wp2shell-affected-${audit_stamp}.txt"
audit_data_tmp="$(mktemp /tmp/qga-wordpress-data.XXXXXX)"
audit_map_tmp="$(mktemp /tmp/qga-wordpress-map.XXXXXX)"

cleanup_audit() {
    rm -f -- "$audit_data_tmp" "$audit_map_tmp"
}
trap cleanup_audit EXIT HUP INT TERM

if [[ -z "$audit_inventory" || ! -f "$audit_inventory" ]]; then
    printf 'Upotreba: %s domain-inventory-YYYYMMDD-HHMMSS.tsv\n' "$0" >&2
    exit 2
fi

if [[ "$audit_profile" != 'wp2shell' && "$audit_profile" != 'minor' ]]; then
    printf 'AUDIT_PROFILE mora biti wp2shell ili minor.\n' >&2
    exit 2
fi

for audit_command in virsh jq base64 awk sort cut mktemp; do
    if ! command -v "$audit_command" >/dev/null 2>&1; then
        printf 'Nedostaje potrebna host komanda: %s\n' "$audit_command" >&2
        exit 1
    fi
done

if ! awk -F '\t' 'NR == 1 {exit !($1 == "vm" && $2 == "source" && $3 == "domain")}' \
    "$audit_inventory"; then
    printf 'Ulaz nije ocekivani domain-inventory TSV fajl.\n' >&2
    exit 2
fi

# Argumenti: maksimalno_trajanje VM apsolutna_putanja [argumenti...]
qga_audit_exec() {
    local audit_limit="$1"
    local audit_vm="$2"
    local audit_executable="$3"
    local audit_arg
    local audit_args='[]'
    local audit_request
    local audit_response
    local audit_status
    local audit_pid
    local audit_rc
    local audit_iteration
    local audit_poll_limit

    shift 3

    if [[ ! "$audit_limit" =~ ^[1-9][0-9]*$ ]] || ((audit_limit > 120)); then
        return 2
    fi

    for audit_arg in "$@"; do
        audit_args="$(
            jq -cn \
                --argjson current "$audit_args" \
                --arg value "$audit_arg" \
                '$current + [$value]'
        )"
    done

    audit_args="$(
        jq -cn \
            --argjson supplied "$audit_args" \
            --arg executable "$audit_executable" \
            --arg duration "${audit_limit}s" \
            '[
                "--signal=TERM",
                "--kill-after=2s",
                $duration,
                $executable
            ] + $supplied'
    )"

    audit_request="$(
        jq -cn --argjson args "$audit_args" '
        {
            execute: "guest-exec",
            arguments: {
                path: "/usr/bin/timeout",
                arg: $args,
                "capture-output": true
            }
        }'
    )"

    audit_response="$(
        virsh --connect "$audit_uri" \
            qemu-agent-command --timeout 5 \
            "$audit_vm" "$audit_request" 2>/dev/null
    )" || return 1

    audit_pid="$(jq -er '.return.pid' <<<"$audit_response" 2>/dev/null)" || return 1
    audit_poll_limit=$(((audit_limit + 5) * 5))

    for ((audit_iteration = 0; audit_iteration < audit_poll_limit; audit_iteration++)); do
        audit_request="$(
            jq -cn --argjson pid "$audit_pid" '
            {
                execute: "guest-exec-status",
                arguments: {pid: $pid}
            }'
        )"

        audit_status="$(
            virsh --connect "$audit_uri" \
                qemu-agent-command --timeout 5 \
                "$audit_vm" "$audit_request" 2>/dev/null
        )" || return 1

        if jq -e '.return.exited == true' <<<"$audit_status" >/dev/null 2>&1; then
            jq -r '.return["out-data"] // empty' <<<"$audit_status" |
                base64 --decode 2>/dev/null || true
            jq -r '.return["err-data"] // empty' <<<"$audit_status" |
                base64 --decode 2>/dev/null || true

            audit_rc="$(jq -r '.return.exitcode // 1' <<<"$audit_status")"
            if [[ "$audit_rc" =~ ^[0-9]+$ ]] && ((audit_rc <= 255)); then
                return "$audit_rc"
            fi
            return 1
        fi

        sleep 0.2
    done

    return 124
}

wp2shell_status() {
    local audit_version="$1"

    if [[ "$audit_profile" == 'minor' ]]; then
        printf 'AFFECTED_VERSION\n'
        return
    fi

    # WordPress pocetna izdanja koriste 6.9 i 7.0, bez zavrsnog ".0".
    if [[ "$audit_version" == '6.9' ]] ||
       [[ "$audit_version" =~ ^6\.9\.[0-4]([-.+].*)?$ ]] ||
       [[ "$audit_version" == '7.0' ]] ||
       [[ "$audit_version" =~ ^7\.0\.[01]([-.+].*)?$ ]]; then
        printf 'AFFECTED_VERSION\n'
    else
        printf 'NOT_IN_PUBLISHED_AFFECTED_RANGE\n'
    fi
}

infer_domain_from_path() {
    local audit_vm="$1"
    local audit_root="$2"
    local audit_domain=''
    local audit_known
    local audit_docroot
    local audit_best_length=0
    local audit_best_offset=-1
    local audit_path_prefix
    local audit_wrapped_root

    # Prvo koristi cPanel API mapiranje domen -> documentroot, ako postoji.
    while IFS=$'\t' read -r audit_known audit_docroot; do
        [[ -n "$audit_known" && -n "$audit_docroot" ]] || continue
        if [[ "$audit_root" == "$audit_docroot" || "$audit_root" == "$audit_docroot/"* ]]; then
            if ((${#audit_docroot} > audit_best_length)); then
                audit_domain="$audit_known"
                audit_best_length=${#audit_docroot}
            fi
        fi
    done < <(awk -F '\t' -v vm="$audit_vm" '$1 == vm {print $2 "\t" $3}' "$audit_map_tmp")

    if [[ -n "$audit_domain" ]]; then
        printf '%s\n' "$audit_domain"
        return
    fi

    # Ako putanja sadrzi vise poznatih domena (Plesk subscription/addon),
    # izaberi najdublju komponentu, odnosno onu najblizu WordPress root-u.
    audit_wrapped_root="/${audit_root#/}/"
    while IFS= read -r audit_known; do
        [[ -n "$audit_known" ]] || continue
        if [[ "$audit_wrapped_root" == *"/$audit_known/"* ]]; then
            audit_path_prefix="${audit_wrapped_root%%/$audit_known/*}"
            if ((${#audit_path_prefix} > audit_best_offset)); then
                audit_domain="$audit_known"
                audit_best_offset=${#audit_path_prefix}
            fi
        fi
    done < <(
        awk -F '\t' -v vm="$audit_vm" 'NR > 1 && $1 == vm {print $3}' \
            "$audit_inventory" | sort -u
    )

    if [[ -n "$audit_domain" ]]; then
        printf '%s\n' "$audit_domain"
        return
    fi

    # Standardne Plesk i myVesta putanje kao fallback.
    if [[ "$audit_root" =~ ^/var/www/vhosts/([^/]+)/ ]]; then
        audit_domain="${BASH_REMATCH[1]}"
    elif [[ "$audit_root" =~ ^/home/[^/]+/web/([^/]+)/public_(html|shtml)(/|$) ]]; then
        audit_domain="${BASH_REMATCH[1]}"
    elif [[ "$audit_root" =~ ^/srv/www/([^/]+)/ ]]; then
        audit_domain="${BASH_REMATCH[1]}"
    fi

    if [[ -n "$audit_domain" ]] &&
       awk -F '\t' -v vm="$audit_vm" -v domain="$audit_domain" \
           'NR > 1 && $1 == vm && $3 == domain {found=1} END {exit !found}' \
           "$audit_inventory"; then
        printf '%s\n' "$audit_domain"
        return
    fi

    if [[ -n "$audit_domain" ]]; then
        printf '%s\n' "$audit_domain"
    else
        printf 'UNMAPPED\n'
    fi
}

mapfile -t audit_vms < <(
    awk -F '\t' 'NR > 1 && $1 != "" {print $1}' "$audit_inventory" | sort -u
)

for audit_vm in "${audit_vms[@]}"; do
    printf 'Proveravam WordPress instalacije na VM: %s\n' "$audit_vm" >&2

    if ! virsh --connect "$audit_uri" \
        qemu-agent-command --timeout 5 \
        "$audit_vm" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
        printf '  Preskacem: Guest Agent nije dostupan.\n' >&2
        continue
    fi

    # cPanel API daje pouzdanije mapiranje proizvoljnog documentroot-a na domen.
    audit_cpanel_json="$(
        qga_audit_exec 20 "$audit_vm" \
            /usr/local/cpanel/bin/whmapi1 \
            --output=json get_domain_info 2>/dev/null || true
    )"

    jq -r '
        .. | objects |
        select(
            (.domain? | type) == "string" and
            (
                (.documentroot? | type) == "string" or
                (.docroot? | type) == "string"
            )
        ) |
        [.domain, (.documentroot // .docroot)] | @tsv
    ' <<<"$audit_cpanel_json" 2>/dev/null |
    while IFS=$'\t' read -r audit_domain audit_docroot; do
        printf '%s\t%s\t%s\n' \
            "$audit_vm" "$audit_domain" "$audit_docroot" >>"$audit_map_tmp"
    done

    # Primarni cPanel documentroot je standardno public_html naloga.
    audit_cpanel_accounts="$(
        qga_audit_exec 20 "$audit_vm" \
            /usr/local/cpanel/bin/whmapi1 \
            --output=json listaccts 2>/dev/null || true
    )"

    jq -r '
        .. | objects |
        select(
            (.domain? | type) == "string" and
            (.user? | type) == "string"
        ) |
        [
            .domain,
            ((.homedir? // ("/home/" + .user)) + "/public_html")
        ] | @tsv
    ' <<<"$audit_cpanel_accounts" 2>/dev/null |
    while IFS=$'\t' read -r audit_domain audit_docroot; do
        printf '%s\t%s\t%s\n' \
            "$audit_vm" "$audit_domain" "$audit_docroot" >>"$audit_map_tmp"
    done

    # Ograniceno na uobicajene web-root stabla i na isti filesystem (-xdev).
    # shellcheck disable=SC2016
    audit_paths="$(
        qga_audit_exec 45 "$audit_vm" /bin/sh -c '
            for audit_root in /var/www /home /srv/www /usr/local/www; do
                [ -d "$audit_root" ] || continue
                /usr/bin/find "$audit_root" \
                    -xdev \
                    \( -path "/home/virtfs" -o -path "*/.trash" \) -prune -o \
                    -type f -path "*/wp-includes/version.php" -print \
                    2>/dev/null
            done
        ' 2>/dev/null || true
    )"

    while IFS= read -r audit_version_file; do
        [[ "$audit_version_file" == /*/wp-includes/version.php ]] || continue

        audit_wp_root="${audit_version_file%/wp-includes/version.php}"
        audit_version="$(
            qga_audit_exec 10 "$audit_vm" /usr/bin/awk '
                /^[[:space:]]*\$wp_version[[:space:]]*=/ {
                    if (match($0, /[0-9]+(\.[0-9]+)+([-.+][A-Za-z0-9.-]+)?/)) {
                        print substr($0, RSTART, RLENGTH)
                        exit
                    }
                }
            ' "$audit_version_file" 2>/dev/null || true
        )"
        audit_version="${audit_version//$'\r'/}"
        audit_version="${audit_version%%$'\n'*}"

        if [[ ! "$audit_version" =~ ^[0-9]+(\.[0-9]+)+([-.+][A-Za-z0-9.-]+)?$ ]]; then
            audit_version='UNKNOWN'
            audit_status='UNKNOWN_VERSION'
        else
            audit_status="$(wp2shell_status "$audit_version")"
        fi

        audit_domain="$(infer_domain_from_path "$audit_vm" "$audit_wp_root")"

        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$audit_vm" \
            "$audit_domain" \
            "$audit_wp_root" \
            "$audit_version" \
            "$audit_status" >>"$audit_data_tmp"
    done <<<"$audit_paths"
done

(
    set -o noclobber
    {
        printf 'vm\tdomain\twordpress_root\tversion\twp2shell_status\n'
        if [[ -s "$audit_data_tmp" ]]; then
            sort -u -t $'\t' -k1,1 -k2,2 -k3,3 "$audit_data_tmp"
        fi
    } >"$audit_report"
) || {
    printf 'Ne mogu bezbedno da napravim %s\n' "$audit_report" >&2
    exit 1
}

(
    set -o noclobber
    if [[ -s "$audit_data_tmp" ]]; then
        awk -F '\t' '$5 == "AFFECTED_VERSION" && $2 != "UNMAPPED" {print $2}' \
            "$audit_data_tmp" | sort -u >"$audit_affected"
    else
        : >"$audit_affected"
    fi
) || {
    printf 'Ne mogu bezbedno da napravim %s\n' "$audit_affected" >&2
    exit 1
}

printf 'WordPress izvestaj: %s\n' "$audit_report"
printf 'Domeni sa pogodenom verzijom: %s\n' "$audit_affected"
printf 'Napomena: UNMAPPED instalacije proveri rucno u TSV izvestaju.\n'
__QGA_WP_AUDIT_END__
__QGA_WP_UPDATE_BEGIN__
#!/usr/bin/env bash

# Kontrolisani WP-CLI minor update kroz QEMU Guest Agent.
# Bez opcije radi preflight bez core/DB-schema update-a. WP-CLI moze osveziti
# svoj cache i WordPress update transiente. --prepare sme da instalira WP-CLI.
# --apply po potrebi instalira WP-CLI, pa menja WordPress core i bazu.

set -u
umask 077
export LC_ALL=C

update_audit="${1:-}"
update_mode="${2:-}"
update_uri="${WP_UPDATE_LIBVIRT_URI:-qemu:///system}"
update_profile="${WP_UPDATE_PROFILE:-wp2shell}"
update_stamp="$(date '+%Y%m%d-%H%M%S')"
update_log="wp-minor-update-${update_stamp}.log"
update_summary="wp-minor-update-${update_stamp}.tsv"
update_tmp="$(mktemp /tmp/qga-wp-update.XXXXXX)"

cleanup_update() {
    rm -f -- "$update_tmp"
}
trap cleanup_update EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -z "$update_audit" || ! -f "$update_audit" ]]; then
    printf 'Upotreba:\n' >&2
    printf '  Preflight: %s wordpress-audit-*.tsv\n' "$0" >&2
    printf '  Priprema:  %s wordpress-audit-*.tsv --prepare\n' "$0" >&2
    printf '  Primena:   %s wordpress-audit-*.tsv --apply\n' "$0" >&2
    exit 2
fi

if [[ -n "$update_mode" && "$update_mode" != '--prepare' && "$update_mode" != '--apply' ]]; then
    printf 'Drugi argument moze biti --prepare ili --apply.\n' >&2
    exit 2
fi

if [[ "$update_profile" != 'wp2shell' && "$update_profile" != 'minor' ]]; then
    printf 'WP_UPDATE_PROFILE mora biti wp2shell ili minor.\n' >&2
    exit 2
fi

for update_command in virsh jq base64 awk sort cut mktemp tee; do
    if ! command -v "$update_command" >/dev/null 2>&1; then
        printf 'Nedostaje potrebna host komanda: %s\n' "$update_command" >&2
        exit 1
    fi
done

if ! awk -F '\t' '
    NR == 1 {
        valid = ($1 == "vm" && $2 == "domain" && $3 == "wordpress_root" && $4 == "version" && $5 == "wp2shell_status")
        exit(valid ? 0 : 1)
    }
' "$update_audit"; then
    printf 'Ulaz nije ocekivani wordpress-audit TSV fajl.\n' >&2
    exit 2
fi

if [[ -e "$update_log" || -e "$update_summary" ]]; then
    printf 'Izlazni fajl vec postoji; odbijam prepisivanje.\n' >&2
    exit 1
fi

(
    set -o noclobber
    : >"$update_log"
    : >"$update_summary"
) || {
    printf 'Ne mogu bezbedno da napravim izlazne fajlove.\n' >&2
    exit 1
}

log_update() {
    printf '%s\n' "$*" | tee -a "$update_log"
}

# Argumenti: maksimalno_trajanje VM apsolutna_putanja [argumenti...]
qga_update_exec() {
    local update_limit="$1"
    local update_vm="$2"
    local update_executable="$3"
    local update_arg
    local update_args='[]'
    local update_request
    local update_response
    local update_status
    local update_pid
    local update_rc
    local update_iteration
    local update_poll_limit

    shift 3

    if [[ ! "$update_limit" =~ ^[1-9][0-9]*$ ]] || ((update_limit > 900)); then
        return 2
    fi

    for update_arg in "$@"; do
        update_args="$(
            jq -cn \
                --argjson current "$update_args" \
                --arg value "$update_arg" \
                '$current + [$value]'
        )"
    done

    update_args="$(
        jq -cn \
            --argjson supplied "$update_args" \
            --arg executable "$update_executable" \
            --arg duration "${update_limit}s" \
            '[
                "--signal=TERM",
                "--kill-after=5s",
                $duration,
                $executable
            ] + $supplied'
    )"

    update_request="$(
        jq -cn --argjson args "$update_args" '
        {
            execute: "guest-exec",
            arguments: {
                path: "/usr/bin/timeout",
                arg: $args,
                "capture-output": true
            }
        }'
    )"

    update_response="$(
        virsh --connect "$update_uri" \
            qemu-agent-command --timeout 10 \
            "$update_vm" "$update_request"
    )" || return 1

    update_pid="$(jq -er '.return.pid' <<<"$update_response" 2>/dev/null)" || return 1
    update_poll_limit=$(((update_limit + 10) * 2))

    for ((update_iteration = 0; update_iteration < update_poll_limit; update_iteration++)); do
        update_request="$(
            jq -cn --argjson pid "$update_pid" '
            {
                execute: "guest-exec-status",
                arguments: {pid: $pid}
            }'
        )"

        update_status="$(
            virsh --connect "$update_uri" \
                qemu-agent-command --timeout 10 \
                "$update_vm" "$update_request"
        )" || return 1

        if jq -e '.return.exited == true' <<<"$update_status" >/dev/null 2>&1; then
            jq -r '.return["out-data"] // empty' <<<"$update_status" |
                base64 --decode 2>/dev/null || true
            jq -r '.return["err-data"] // empty' <<<"$update_status" |
                base64 --decode 2>/dev/null || true

            update_rc="$(jq -r '.return.exitcode // 1' <<<"$update_status")"
            if [[ "$update_rc" =~ ^[0-9]+$ ]] && ((update_rc <= 255)); then
                return "$update_rc"
            fi
            return 1
        fi

        sleep 0.5
    done

    return 124
}

run_guest_logged() {
    local update_label="$1"
    local update_limit="$2"
    local update_vm="$3"
    local update_output
    local update_rc

    shift 3
    log_update "--- ${update_label} ---"
    update_output="$(qga_update_exec "$update_limit" "$update_vm" "$@" 2>&1)"
    update_rc=$?
    if [[ -n "$update_output" ]]; then
        printf '%s\n' "$update_output" | tee -a "$update_log"
    fi
    log_update "exit_code=${update_rc}"
    return "$update_rc"
}

run_as_site_user() {
    local update_limit="$1"
    local update_vm="$2"
    local update_owner="$3"
    local update_home="$4"
    local update_label="$5"

    shift 5
    run_guest_logged \
        "$update_label" "$update_limit" "$update_vm" \
        /usr/sbin/runuser -u "$update_owner" -- \
        /bin/sh -c 'umask 077; exec "$@"' qga-wp-update \
        /usr/bin/env \
        "HOME=$update_home" \
        "WP_CLI_CACHE_DIR=$update_home/.wp-cli/cache" \
        "$@"
}

install_guest_wp_cli() {
    local update_vm="$1"
    local update_php_bin="$2"

    run_guest_logged \
        'wp_cli_verified_install' 240 "$update_vm" \
        /bin/sh -c '
            set -eu
            php_bin=$1
            target=/usr/local/bin/wp
            expected_fingerprint=63AF7AA15067C05616FDDD88A3A2E8F226F0BC06
            phar_url=https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
            signature_url=https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar.asc
            key_url=https://raw.githubusercontent.com/wp-cli/builds/gh-pages/wp-cli.pgp

            for required in /usr/bin/curl /usr/bin/gpg /usr/bin/mktemp /usr/bin/find /usr/bin/install /usr/bin/awk; do
                if [ ! -x "$required" ]; then
                    printf "Nedostaje alat potreban za proverenu WP-CLI instalaciju: %s\n" "$required" >&2
                    exit 1
                fi
            done
            if [ ! -x "$php_bin" ]; then
                printf "PHP CLI nije izvrsan: %s\n" "$php_bin" >&2
                exit 1
            fi
            if [ -e "$target" ]; then
                printf "Odbijam da prepisem postojeci, ali neupotrebljiv fajl: %s\n" "$target" >&2
                exit 1
            fi

            temp_dir=$(/usr/bin/mktemp -d /tmp/wp-cli-install.XXXXXX)
            cleanup_wp_cli_temp() {
                case "$temp_dir" in
                    /tmp/wp-cli-install.??????)
                        /usr/bin/find "$temp_dir" -depth -delete 2>/dev/null || true
                        ;;
                esac
            }
            trap cleanup_wp_cli_temp EXIT HUP INT TERM
            /usr/bin/install -d -m 0700 "$temp_dir/gnupg"

            /usr/bin/curl --fail --show-error --silent --location \
                --output "$temp_dir/wp-cli.phar" "$phar_url"
            /usr/bin/curl --fail --show-error --silent --location \
                --output "$temp_dir/wp-cli.phar.asc" "$signature_url"
            /usr/bin/curl --fail --show-error --silent --location \
                --output "$temp_dir/wp-cli.pgp" "$key_url"

            /usr/bin/gpg --batch --homedir "$temp_dir/gnupg" \
                --import "$temp_dir/wp-cli.pgp"
            actual_fingerprint=$(
                /usr/bin/gpg --batch --homedir "$temp_dir/gnupg" \
                    --with-colons --fingerprint releases@wp-cli.org |
                    /usr/bin/awk -F: "$2"
            )
            if [ "$actual_fingerprint" != "$expected_fingerprint" ]; then
                printf "Pogresan WP-CLI potpisni fingerprint: %s\n" "$actual_fingerprint" >&2
                exit 1
            fi
            /usr/bin/gpg --batch --homedir "$temp_dir/gnupg" \
                --verify "$temp_dir/wp-cli.phar.asc" "$temp_dir/wp-cli.phar"
            "$php_bin" "$temp_dir/wp-cli.phar" --info

            /usr/bin/install --owner=root --group=root --mode=0755 \
                "$temp_dir/wp-cli.phar" "$target"
            "$php_bin" "$target" --info
            printf "WP-CLI je instaliran kao root:root 0755 u %s\n" "$target"
        ' qga-wp-cli-install "$update_php_bin" \
        '$1 == "fpr" {print $10; exit}'
}

get_guest_value() {
    local update_limit="$1"
    local update_vm="$2"
    shift 2
    qga_update_exec "$update_limit" "$update_vm" "$@" 2>/dev/null |
        awk 'NF {line=$0} END {print line}'
}

get_guest_wp_version() {
    local update_limit="$1"
    local update_vm="$2"
    shift 2
    qga_update_exec "$update_limit" "$update_vm" "$@" 2>/dev/null |
        awk '/^[0-9]+(\.[0-9]+)+([-.+][A-Za-z0-9.-]+)?$/ {version=$0} END {print version}'
}

is_affected_version() {
    local update_version="$1"
    if [[ "$update_profile" == 'minor' ]]; then
        [[ "$update_version" =~ ^[0-9]+(\.[0-9]+)+([-.+][A-Za-z0-9.-]+)?$ ]]
        return
    fi
    [[ "$update_version" == '6.9' ]] ||
    [[ "$update_version" =~ ^6\.9\.[0-4]([-.+].*)?$ ]] ||
    [[ "$update_version" == '7.0' ]] ||
    [[ "$update_version" =~ ^7\.0\.[01]([-.+].*)?$ ]]
}

same_release_branch() {
    local update_before="$1"
    local update_after="$2"
    local update_before_branch
    local update_after_branch

    update_before_branch="$(awk -F . '{print $1 "." $2}' <<<"$update_before")"
    update_after_branch="$(awk -F . '{print $1 "." $2}' <<<"$update_after")"
    [[ "$update_before_branch" == "$update_after_branch" ]]
}

printf 'vm\tdomain\twordpress_root\towner\tbefore\tafter\tresult\tbackup\n' \
    >>"$update_summary"

mapfile -t update_rows < <(
    awk -F '\t' '
        NR > 1 && $5 == "AFFECTED_VERSION" {
            print $1 "\t" $2 "\t" $3 "\t" $4
        }
    ' "$update_audit" | sort -u -t $'\t' -k1,1 -k3,3
)

if ((${#update_rows[@]} == 0)); then
    log_update 'Nema instalacija sa statusom AFFECTED_VERSION.'
    exit 0
fi

declare -A update_php_bin_by_vm=()
declare -A update_php_checked_by_vm=()
declare -A update_wp_bin_by_vm=()
declare -A update_wp_checked_by_vm=()
update_index=0

for update_row in "${update_rows[@]}"; do
    IFS=$'\t' read -r update_vm update_domain update_root update_audit_version \
        <<<"$update_row"
    update_index=$((update_index + 1))
    update_result='FAILED_PREFLIGHT'
    update_owner='UNKNOWN'
    update_before='UNKNOWN'
    update_after='UNKNOWN'
    update_backup='NONE'

    log_update ''
    log_update "========== ${update_index}/${#update_rows[@]} ${update_vm} ${update_domain} =========="
    log_update "wordpress_root=${update_root}"
    log_update "audit_version=${update_audit_version}"

    if ! virsh --connect "$update_uri" \
        qemu-agent-command --timeout 10 \
        "$update_vm" '{"execute":"guest-ping"}' >/dev/null 2>&1; then
        log_update 'ERROR: QEMU Guest Agent nije dostupan.'
        update_result='SKIPPED_NO_QGA'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    update_php_bin="${update_php_bin_by_vm[$update_vm]:-}"
    if [[ -z "${update_php_checked_by_vm[$update_vm]:-}" ]]; then
        update_php_checked_by_vm[$update_vm]=1
        update_php_bin="$(get_guest_value 20 "$update_vm" /bin/sh -c '
            php_test=$1
            for candidate in \
                /usr/bin/php \
                /usr/bin/php8.5 /usr/bin/php8.4 /usr/bin/php8.3 \
                /usr/bin/php8.2 /usr/bin/php8.1 /usr/bin/php8.0 \
                /usr/bin/php7.4 \
                /opt/plesk/php/8.5/bin/php /opt/plesk/php/8.4/bin/php \
                /opt/plesk/php/8.3/bin/php /opt/plesk/php/8.2/bin/php \
                /opt/plesk/php/8.1/bin/php /opt/plesk/php/8.0/bin/php \
                /opt/plesk/php/7.4/bin/php; do
                if [ -x "$candidate" ] && "$candidate" -r "$php_test" >/dev/null 2>&1; then
                    printf "%s\n" "$candidate"
                    exit 0
                fi
            done
            exit 0
        ' qga-php-check "exit((PHP_VERSION_ID >= 70224 && extension_loaded('mysqli')) ? 0 : 1);")"
        if [[ "$update_php_bin" == /* ]]; then
            update_php_bin_by_vm[$update_vm]="$update_php_bin"
        else
            update_php_bin=''
        fi
    fi

    if [[ -z "$update_php_bin" ]]; then
        log_update 'ERROR: Nije pronadjen podrzan PHP CLI sa mysqli ekstenzijom.'
        update_result='SKIPPED_NO_PHP_CLI'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi
    log_update "php_cli=${update_php_bin}"

    update_wp_bin="${update_wp_bin_by_vm[$update_vm]:-}"
    if [[ -z "${update_wp_checked_by_vm[$update_vm]:-}" ]]; then
        update_wp_checked_by_vm[$update_vm]=1
        update_wp_bin="$(get_guest_value 30 "$update_vm" /bin/sh -c '
            php_bin=$1
            {
                for candidate in \
                    /usr/local/bin/wp \
                    /usr/bin/wp \
                    /usr/local/sbin/wp \
                    /usr/local/vesta/bin/wp \
                    /opt/wp-cli/wp \
                    /opt/wp-cli/bin/wp; do
                    printf "%s\n" "$candidate"
                done
                /usr/bin/find /usr/local /usr/bin /opt \
                    -xdev -maxdepth 6 \
                    \( -type f -o -type l \) \
                    -name wp -print 2>/dev/null
            } | while IFS= read -r candidate; do
                if [ -f "$candidate" ] && "$php_bin" "$candidate" --info >/dev/null 2>&1; then
                    printf "%s\n" "$candidate"
                    exit 0
                fi
            done
            exit 0
        ' qga-wp-check "$update_php_bin")"
        if [[ "$update_wp_bin" == /* ]]; then
            update_wp_bin_by_vm[$update_vm]="$update_wp_bin"
        else
            update_wp_bin=''
        fi
    fi

    if [[ -z "$update_wp_bin" && -z "$update_mode" ]]; then
        log_update 'NEEDS_WPCLI_INSTALL: Pokreni --prepare; preflight ne menja gosta.'
        update_result='NEEDS_WPCLI_INSTALL'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if [[ -z "$update_wp_bin" ]]; then
        if ! install_guest_wp_cli "$update_vm" "$update_php_bin"; then
            log_update 'ERROR: Proverena WP-CLI instalacija nije uspela.'
            update_result='SKIPPED_WPCLI_INSTALL_FAILED'
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$update_vm" "$update_domain" "$update_root" "$update_owner" \
                "$update_before" "$update_after" "$update_result" "$update_backup" \
                >>"$update_tmp"
            continue
        fi
        update_wp_bin=/usr/local/bin/wp
        update_wp_bin_by_vm[$update_vm]="$update_wp_bin"
    fi
    log_update "wp_cli=${update_wp_bin}"

    update_owner="$(get_guest_value 10 "$update_vm" /bin/sh -c '
        root=$1
        if [ -f "$root/wp-config.php" ]; then
            /usr/bin/stat --format=%U -- "$root/wp-config.php"
        else
            /usr/bin/stat --format=%U -- "$root"
        fi
    ' qga-owner "$update_root")"

    if [[ ! "$update_owner" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*\$?$ ]]; then
        log_update "ERROR: Neispravan ili nepoznat vlasnik: ${update_owner}"
        update_result='SKIPPED_BAD_OWNER'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    update_uid="$(get_guest_value 10 "$update_vm" /usr/bin/id -u "$update_owner")"
    if [[ "$update_owner" == 'root' || "$update_uid" == '0' || ! "$update_uid" =~ ^[0-9]+$ ]]; then
        log_update "ERROR: Odbijam izvrsavanje kao root/UID 0 (${update_owner})."
        update_result='SKIPPED_ROOT_OWNER'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi
    log_update "unix_owner=${update_owner} uid=${update_uid}"

    update_passwd="$(get_guest_value 10 "$update_vm" /usr/bin/getent passwd "$update_owner")"
    update_home="$(awk -F : 'NF >= 7 {print $6}' <<<"$update_passwd")"
    if [[ "$update_home" != /* ]]; then
        log_update 'ERROR: Nije moguce utvrditi home direktorijum vlasnika.'
        update_result='SKIPPED_NO_HOME'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi
    log_update "unix_home=${update_home}"

    run_guest_logged \
        'permissions_before' 15 "$update_vm" \
        /usr/bin/stat --format='%U:%G %a %n' -- \
        "$update_root" \
        "$update_root/wp-includes/version.php" \
        "$update_root/wp-admin" \
        "$update_root/wp-includes" || true

    if ! run_as_site_user \
        15 "$update_vm" "$update_owner" "$update_home" \
        'writability_check' \
        /usr/bin/test \
        -w "$update_root" \
        -a -w "$update_root/wp-admin" \
        -a -w "$update_root/wp-includes"; then
        log_update 'ERROR: Instalacija nije upisiva kao njen Unix vlasnik; chmod/chown se ne menjaju.'
        update_result='SKIPPED_NOT_WRITABLE'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    update_common=(
        "--path=$update_root"
        --skip-plugins
        --skip-themes
        --skip-packages
        --no-color
    )

    run_as_site_user \
        30 "$update_vm" "$update_owner" "$update_home" \
        'wp_cli_info' \
        "$update_php_bin" "$update_wp_bin" --info || true

    run_as_site_user \
        30 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_version_raw' \
        "$update_php_bin" "$update_wp_bin" core version "${update_common[@]}" || true

    update_before="$(
        get_guest_wp_version 30 "$update_vm" \
            /usr/sbin/runuser -u "$update_owner" -- \
            /bin/sh -c 'umask 077; exec "$@"' qga-wp-update \
            /usr/bin/env \
            "HOME=$update_home" \
            "WP_CLI_CACHE_DIR=$update_home/.wp-cli/cache" \
            "$update_php_bin" "$update_wp_bin" core version "${update_common[@]}"
    )"
    log_update "version_before=${update_before}"

    if [[ ! "$update_before" =~ ^[0-9]+(\.[0-9]+)+([-.+][A-Za-z0-9.-]+)?$ ]]; then
        log_update 'ERROR: WP-CLI nije vratio validnu trenutnu verziju.'
        update_result='SKIPPED_BAD_VERSION'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if ! is_affected_version "$update_before"; then
        log_update 'INFO: Instalacija vise nije u pogodenom opsegu; preskacem.'
        update_after="$update_before"
        update_result='ALREADY_NOT_AFFECTED'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if ! run_as_site_user \
        60 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_is_installed' \
        "$update_php_bin" "$update_wp_bin" core is-installed "${update_common[@]}"; then
        log_update 'ERROR: WP-CLI ne potvrduje instaliran WordPress; fail-closed preskacem ovu instalaciju.'
        run_as_site_user \
            90 "$update_vm" "$update_owner" "$update_home" \
            'wp_db_check_diagnostic_only' \
            "$update_php_bin" "$update_wp_bin" db check "${update_common[@]}" || true
        update_result='SKIPPED_NOT_INSTALLED'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if ! run_as_site_user \
        90 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_check_update_minor' \
        "$update_php_bin" "$update_wp_bin" core check-update --minor --force-check \
        "${update_common[@]}"; then
        log_update 'ERROR: Provera minor update-a nije uspela; fail-closed preskacem ovu instalaciju.'
        update_result='SKIPPED_UPDATE_CHECK_FAILED'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if [[ "$update_mode" != '--apply' ]]; then
        update_after="$update_before"
        update_result='PREFLIGHT_OK'
        if [[ "$update_mode" == '--prepare' ]]; then
            log_update 'PREFLIGHT_OK: Priprema je zavrsena; pokreni --apply za backup i update.'
        else
            log_update 'PREFLIGHT_OK: Pokreni sa --apply za backup i update.'
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    update_backup_dir="$update_home/.wp-core-update-backups/$update_stamp"
    update_safe_domain="${update_domain//[^a-zA-Z0-9._-]/_}"
    update_backup="$update_backup_dir/${update_safe_domain}-${update_index}.sql"

    if ! run_as_site_user \
        30 "$update_vm" "$update_owner" "$update_home" \
        'create_backup_directory' \
        /usr/bin/mkdir -p -- "$update_backup_dir"; then
        log_update 'ERROR: Ne mogu da napravim backup direktorijum kao vlasnik sajta.'
        update_result='SKIPPED_BACKUP_DIR_FAILED'
        update_backup='NONE'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if ! run_as_site_user \
        600 "$update_vm" "$update_owner" "$update_home" \
        'wp_db_export' \
        "$update_php_bin" "$update_wp_bin" db export "$update_backup" \
        "${update_common[@]}"; then
        log_update 'ERROR: DB export nije uspeo; core update se ne pokrece.'
        update_result='SKIPPED_DB_BACKUP_FAILED'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    run_as_site_user \
        180 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_verify_checksums_before' \
        "$update_php_bin" "$update_wp_bin" core verify-checksums "${update_common[@]}" || true

    if ! run_as_site_user \
        600 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_update_minor' \
        "$update_php_bin" "$update_wp_bin" core update --minor "${update_common[@]}"; then
        log_update 'ERROR: wp core update --minor nije uspeo.'
        update_result='FAILED_CORE_UPDATE'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    update_after="$(
        get_guest_wp_version 30 "$update_vm" \
            /usr/sbin/runuser -u "$update_owner" -- \
            /bin/sh -c 'umask 077; exec "$@"' qga-wp-update \
            /usr/bin/env \
            "HOME=$update_home" \
            "WP_CLI_CACHE_DIR=$update_home/.wp-cli/cache" \
            "$update_php_bin" "$update_wp_bin" core version "${update_common[@]}"
    )"
    log_update "version_after=${update_after}"

    if ! same_release_branch "$update_before" "$update_after"; then
        log_update 'ERROR: Verzija posle update-a nije na istoj release grani.'
        update_result='FAILED_BRANCH_GUARD'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$update_vm" "$update_domain" "$update_root" "$update_owner" \
            "$update_before" "$update_after" "$update_result" "$update_backup" \
            >>"$update_tmp"
        continue
    fi

    if is_affected_version "$update_after"; then
        if [[ "$update_profile" == 'wp2shell' ]]; then
            log_update 'ERROR: Verzija je i dalje u pogodenom opsegu.'
            update_result='FAILED_STILL_AFFECTED'
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$update_vm" "$update_domain" "$update_root" "$update_owner" \
                "$update_before" "$update_after" "$update_result" "$update_backup" \
                >>"$update_tmp"
            continue
        fi
    fi

    if run_as_site_user \
        60 "$update_vm" "$update_owner" "$update_home" \
        'wp_multisite_detection' \
        "$update_php_bin" "$update_wp_bin" core is-installed --network "${update_common[@]}"; then
        update_db_args=(core update-db --network)
    else
        update_db_args=(core update-db)
    fi

    if ! run_as_site_user \
        600 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_update_db' \
        "$update_php_bin" "$update_wp_bin" "${update_db_args[@]}" "${update_common[@]}"; then
        log_update 'ERROR: Core fajlovi jesu azurirani, ali update-db nije uspeo.'
        update_result='UPDATED_DB_UPDATE_FAILED'
    else
        if [[ "$update_before" == "$update_after" ]]; then
            update_result='ALREADY_CURRENT'
        else
            update_result='UPDATED_OK'
        fi
    fi

    if ! run_as_site_user \
        180 "$update_vm" "$update_owner" "$update_home" \
        'wp_core_verify_checksums_after' \
        "$update_php_bin" "$update_wp_bin" core verify-checksums "${update_common[@]}"; then
        log_update 'WARNING: Post-update checksum provera nije prosla.'
        if [[ "$update_result" == 'UPDATED_OK' ]]; then
            update_result='UPDATED_CHECKSUM_WARNING'
        fi
    fi

    run_guest_logged \
        'permissions_after' 15 "$update_vm" \
        /usr/bin/stat --format='%U:%G %a %n' -- \
        "$update_root" \
        "$update_root/wp-includes/version.php" \
        "$update_root/wp-admin" \
        "$update_root/wp-includes" || true

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$update_vm" "$update_domain" "$update_root" "$update_owner" \
        "$update_before" "$update_after" "$update_result" "$update_backup" \
        >>"$update_tmp"
done

sort -u -t $'\t' -k1,1 -k3,3 "$update_tmp" >>"$update_summary"

log_update ''
log_update "Kompletan log: ${update_log}"
log_update "Rezime: ${update_summary}"
if [[ "$update_mode" == '--apply' ]]; then
    log_update 'Rezim: APPLY'
    update_failures="$(
        awk -F '\t' '
            NR > 1 && $7 != "UPDATED_OK" && $7 != "ALREADY_CURRENT" && $7 != "ALREADY_NOT_AFFECTED" {count++}
            END {print count + 0}
        ' "$update_summary"
    )"
elif [[ "$update_mode" == '--prepare' ]]; then
    log_update 'Rezim: PREPARE (bez core/DB-schema update-a; WP-CLI je po potrebi instaliran)'
    update_failures="$(
        awk -F '\t' '
            NR > 1 && $7 != "PREFLIGHT_OK" && $7 != "ALREADY_NOT_AFFECTED" {count++}
            END {print count + 0}
        ' "$update_summary"
    )"
else
    log_update 'Rezim: PREFLIGHT (bez core/DB-schema update-a; cache/transienti mogu biti osvezeni)'
    update_failures="$(
        awk -F '\t' '
            NR > 1 && $7 != "PREFLIGHT_OK" && $7 != "ALREADY_NOT_AFFECTED" {count++}
            END {print count + 0}
        ' "$update_summary"
    )"
fi

log_update "Broj neuspesnih ili upozoravajucih stavki: ${update_failures}"
if ((update_failures > 0)); then
    exit 1
fi
exit 0
__QGA_WP_UPDATE_END__
