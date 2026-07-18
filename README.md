# QGA WordPress Manager

Interaktivni alat za bezbedan inventar, proveru i WordPress minor update na
Linux virtuelnim mašinama preko libvirt/QEMU Guest Agenta.

Podržava cPanel, Plesk, Vesta/myVesta, nginx i Apache. Ne koristi SSH, ne
skenira sajtove preko interneta i ne restartuje VM ili web servise.

## Najbrži početak

Na Debian/libvirt hypervisoru:

```bash
chmod 0700 qga-wp-manager.sh
./qga-wp-manager.sh
```

To je sve. Pokretanje bez argumenata otvara meni:

```text
  1) Proveri hypervisor, zavisnosti i QEMU Guest Agent
  2) Kompletna bezbedna provera - wp2shell profil (preporučeno)
  3) Kompletna provera svih minor update-a
  4) Napravi samo inventar domena
  5) Pronađi i analiziraj WordPress instalacije
  6) Dry-run / preflight nad postojećim audit TSV-om
  7) Pripremi WP-CLI gde nedostaje
  8) Primeni minor update uz DB backup
  9) Promeni URI, profil ili direktorijum izveštaja
 10) Izdvoji ugrađene module radi revizije
  0) Izlaz
```

Za prvu proveru izaberi redom:

1. `1` — proveri host, VM stanja i QEMU Guest Agent;
2. `2` — pokreni kompletan `wp2shell` inventory, audit i dry-run;
3. pregledaj generisani TSV rezime i kompletan LOG;
4. `7` — samo ako je prijavljeno da WP-CLI nedostaje;
5. ponovi dry-run;
6. `8` — primeni update tek kada je ishod očekivan.

Opcije `7` i `8` zahtevaju da korisnik ukuca tačno `PREPARE`, odnosno
`APPLY`. Enter ili bilo koji drugi odgovor otkazuje radnju.

## Profili

### `wp2shell` — podrazumevani i preporučeni

Obrađuje samo verzije koje odgovaraju ugrađenom objavljenom pogođenom opsegu.
Ovo je bezbedniji izbor za ciljanu sanaciju.

### `minor`

Obrađuje sve pronađene WordPress instalacije, ali koristi isključivo:

```text
wp core update --minor
```

Posle update-a proverava da `major.minor` grana nije promenjena. Na primer,
`6.9.4 → 6.9.5` jeste dozvoljeno, dok prelazak sa `6.9` na `7.0` nije.

## Šta rade faze

### Host check

Proverava lokalne zavisnosti, listu VM-ova, njihovo stanje i dostupnost QEMU
Guest Agenta. Ne izvršava WordPress operacije.

### Inventory

Čita domene iz dostupnih kontrolnih panela i aktivnih web konfiguracija:

- cPanel/WHM API;
- Plesk CLI;
- Vesta/myVesta CLI;
- `nginx -T`;
- Apache virtual-host pregled.

Rezultat je detaljan TSV i jedinstvena TXT lista domena.

### Audit

U uobičajenim web-root stablima traži `wp-includes/version.php`, čita verziju
bez izvršavanja PHP-a i mapira root na domen. Audit ne menja gosta.

### Dry-run / preflight

Proverava:

- PHP CLI i `mysqli`;
- WP-CLI;
- Unix vlasnika i njegov home;
- postojeće ownership/permission vrednosti;
- da vlasnik može da piše u potrebne WordPress direktorijume;
- `wp core is-installed`;
- dostupnost minor update-a.

Dry-run ne menja WordPress core niti DB šemu. WP-CLI može osvežiti svoj cache
i WordPress update transiente.

### Prepare

Ako WP-CLI nedostaje, preuzima zvanični PHAR, `.asc` potpis i javni ključ,
proverava tačan objavljeni fingerprint i GPG potpis, testira PHAR pa ga
instalira kao:

```text
root:root 0755 /usr/local/bin/wp
```

Prepare ne radi WordPress core ili DB-schema update.

### Apply

Za svaku instalaciju pojedinačno:

1. ponavlja sve fail-closed provere;
2. izvršava komande kao Unix vlasnik sajta, nikada kao root;
3. pravi SQL backup;
4. proverava core checksums pre update-a;
5. pokreće samo `wp core update --minor`;
6. potvrđuje novu verziju i istu release granu;
7. pokreće `wp core update-db`;
8. ponavlja checksum i permission pregled.

WordPress tokom core update-a može automatski ažurirati prevode.

## Gde su backup-i i izveštaji

SQL backup se čuva kao vlasnik sajta u:

```text
~/.wp-core-update-backups/TIMESTAMP/
```

Skripta pravi DB backup, ali ne pravi kopiju WordPress core fajlova.

Izveštaji koriste `umask 077` i ne prepisuju postojeće fajlove:

- `domain-inventory-*.tsv` — VM, izvor i domen;
- `domains-*.txt` — jedinstvena lista domena;
- `wordpress-audit-*.tsv` — root, verzija i status;
- `wp-minor-update-*.log` — kompletan izlaz svih komandi;
- `wp-minor-update-*.tsv` — konačan rezultat i putanja DB backup-a.

## Kako čitati rezultat

Najvažnija kolona u konačnom TSV-u je `result`:

| Rezultat | Značenje |
|---|---|
| `UPDATED_OK` | Update, DB provera i post-update checksum su prošli |
| `ALREADY_CURRENT` | Nema novijeg minor izdanja |
| `ALREADY_NOT_AFFECTED` | Više nije kandidat za izabrani profil |
| `PREFLIGHT_OK` | Provere su prošle; update nije pokrenut |
| `SKIPPED_*` | Stavka je fail-closed preskočena |
| `FAILED_*` | Operacija je počela, ali određena faza nije prošla |

Exit kod `1` ne mora značiti da su svi update-i pali. Jedna problematična
instalacija se preskače, dok ostale nastavljaju. Zato uvek pregledaj TSV i LOG.

## Bezbednosne garancije

- QGA JSON se gradi preko `jq`; nazivi i putanje nisu direktno interpolirani.
- Svaka guest komanda ima timeout i ograničen polling.
- Nema `guest-file-write`, shutdown/reboot operacija ili restarta servisa.
- Nema automatskog `chmod` ili `chown` nad WordPress stablom.
- Root/UID 0 owner se odbija.
- Neupisiv root, nepoznat owner, neuspešan `is-installed`, update check ili DB
  export blokiraju update samo te instalacije.
- Privremeni i izlazni fajlovi koriste restriktivne dozvole.
- Skripta ne briše fajlove označene checksum upozorenjem.
- Nema automatskog restore-a; putanja svakog SQL backup-a ostaje u rezimeu.

Checksum poruka `File should not exist` nije automatski dokaz kompromitovanja.
Takve fajlove pregledaj ručno i nemoj ih naslepo brisati.

## Zahtevi

Hypervisor:

- Bash 4+;
- `virsh`, `jq`, `base64`, `awk`, `sort`, `cut`, `mktemp`, `tee`;
- dozvola za izabrani libvirt URI, podrazumevano `qemu:///system`.

Linux gost:

- aktivan QEMU Guest Agent;
- `/usr/bin/timeout` i `runuser`;
- podržan PHP CLI sa `mysqli` za WP-CLI faze;
- `curl`, `gpg`, `install`, `find` i `awk` samo ako je potrebna WP-CLI
  instalacija.

## Napredna automatizacija

Interaktivni meni je preporučen. Komandni režim je zadržan za CI/cron i
postojeće automatizacije:

```bash
./qga-wp-manager.sh host-check
./qga-wp-manager.sh check --profile wp2shell --output-dir reports
./qga-wp-manager.sh audit --inventory INVENTORY.tsv --profile minor
./qga-wp-manager.sh dry-run --audit AUDIT.tsv --profile minor
./qga-wp-manager.sh prepare --audit AUDIT.tsv --confirm PREPARE
./qga-wp-manager.sh apply --audit AUDIT.tsv --confirm APPLY
```

Kompletna pomoć:

```bash
./qga-wp-manager.sh --help
```

## Revizija ugrađenih modula

Skripta je jedan prenosiv fajl, ali ugrađeni izvori nisu sakriveni. Iz menija
izaberi `10`, ili koristi:

```bash
mkdir -m 0700 review
./qga-wp-manager.sh extract-sources --output-dir review
bash -n review/*.sh
```

Komanda odbija prepisivanje postojećih fajlova.

## Ograničenja

- Inventar obrađuje aktivne VM-ove sa dostupnim QGA.
- Nestandardni web-root može ostati `UNMAPPED`.
- Pogrešan WordPress `table_prefix` zahteva ručnu proveru i biće preskočen.
- WordPress instalacija čiji je vlasnik root namerno se ne ažurira.
- Alat ne proverava da li je sajt ranije kompromitovan; verzijski update nije
  zamena za incident-response ili malware pregled.
