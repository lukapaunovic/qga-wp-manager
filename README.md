# QGA WordPress Manager

Jedan Bash fajl za inventar, proveru i kontrolisani WordPress minor update na
Linux virtuelnim masinama preko libvirt/QEMU Guest Agenta.

Podrazumevani profil je `wp2shell`. Profil `minor` obuhvata sve pronadjene
WordPress instalacije i koristi iskljucivo `wp core update --minor`.

## Zahtevi

Na hypervisoru: Bash 4+, `virsh`, `jq`, `base64`, `awk`, `sort`, `cut`,
`mktemp` i pristup odgovarajucem libvirt URI-ju. Gost mora imati aktivan
QEMU Guest Agent, `/usr/bin/timeout`, `runuser` i podrzan PHP CLI sa `mysqli`.

## Brzi pocetak

```bash
chmod 0700 qga-wp-manager.sh
./qga-wp-manager.sh host-check
mkdir -m 0700 reports
./qga-wp-manager.sh check --profile wp2shell --output-dir reports
```

`check` objedinjuje inventory, audit i dry-run. Ne radi core niti DB-schema
update, ali WP-CLI moze osveziti svoj cache i WordPress update transiente.

Za eksplicitni tok u koracima:

```bash
./qga-wp-manager.sh inventory --output-dir reports
./qga-wp-manager.sh audit \
  --inventory reports/domain-inventory-YYYYMMDD-HHMMSS.tsv \
  --profile wp2shell --output-dir reports
./qga-wp-manager.sh dry-run \
  --audit reports/wordpress-audit-YYYYMMDD-HHMMSS.tsv \
  --profile wp2shell --output-dir reports
```

Ako WP-CLI nedostaje:

```bash
./qga-wp-manager.sh prepare \
  --audit reports/wordpress-audit-YYYYMMDD-HHMMSS.tsv \
  --profile wp2shell --output-dir reports --confirm PREPARE
```

Primena:

```bash
./qga-wp-manager.sh apply \
  --audit reports/wordpress-audit-YYYYMMDD-HHMMSS.tsv \
  --profile wp2shell --output-dir reports --confirm APPLY
```

Za redovno minor odrzavanje zameniti `--profile wp2shell` sa
`--profile minor` u audit, dry-run/prepare i apply koracima.

## Bezbednosni model

- Inventory i audit koriste samo QGA i lokalne read-only izvore u gostu.
- Nema SSH-a, HTTP skeniranja, restarta niti promene web konfiguracije.
- JSON argumenti za QGA grade se kroz `jq`; vrednosti se ne interpoliraju u
  komandne stringove.
- Svaka guest komanda ima timeout i ogranicen polling.
- `prepare` preuzima WP-CLI sa zvanicnog izvora, proverava GPG potpis i tacan
  objavljeni fingerprint, pa instalira `/usr/local/bin/wp` kao `root:root 0755`.
- WordPress komande se izvrsavaju kroz `runuser` kao vlasnik `wp-config.php`.
- Root/UID 0 owner, nepoznat owner, neupisiv root, neuspesan preflight ili
  neuspesan DB export izazivaju fail-closed preskakanje instalacije.
- Pre update-a pravi se SQL backup u
  `~/.wp-core-update-backups/TIMESTAMP/`. Skripta ne pravi kopiju core fajlova.
- `apply` ne radi `chmod`, `chown`, restart servisa niti automatski restore.
- Posle update-a proverava novu verziju, istu major.minor granu, DB update i
  WordPress checksums. WordPress tokom core update-a moze azurirati prevode.

## Izlazi i exit kodovi

Izvestaji se kreiraju sa `umask 077` i nikada se ne prepisuju. Glavni izlazi
su domain inventory TSV/TXT, WordPress audit TSV, kompletan update LOG i
rezime TSV sa putanjom svakog DB backup-a.

- `0`: sve trazene stavke su uspesne ili vec nisu kandidati;
- `1`: najmanje jedna VM/instalacija je preskocena, neuspesna ili upozoravajuca;
- `2`: pogresna upotreba ili nevalidan ulaz.

Jedna losa instalacija ne zaustavlja obradu ostalih, ali se za nju update ne
pokrece. Pregledati rezime i kompletan log, ne samo zavrsni exit kod.

## Revizija ugrađenih modula

Samostalni fajl sadrzi tri citljiva Bash modula. Mogu se izdvojiti bez kontakta
sa VM-ovima:

```bash
mkdir -m 0700 review
./qga-wp-manager.sh extract-sources --output-dir review
bash -n review/*.sh
```

Komanda odbija prepisivanje postojecih izdvojenih fajlova.

## Ogranicenja

Podrzani su uobicajeni Linux cPanel, Plesk, Vesta/myVesta, nginx i Apache
rasporedi. Nestandardni web-root, pogresan WordPress `table_prefix`, neaktivna
VM, nedostupan QGA ili WordPress sa root vlasnistvom zahtevaju rucnu proveru.
Checksum upozorenje za dodatni fajl nije automatski dokaz kompromitovanja i
skripta takve fajlove namerno ne brise.
