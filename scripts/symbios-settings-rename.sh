#!/bin/bash
# SymbiOS - Manage named rename and ignore rule sets.
#
# Rules are stored in <config_dir>/rename-rules.yml through symbios-config.py,
# not in the git checkout. This script owns the defaults and the WebUI schema;
# runtime consumers read the effective rules through symbios-rename-rules.sh.
#
# Rule text is Perl code (see symbios-file-rename.pl). Only administrators
# should edit it, but keeping it in config makes it backup-able and editable
# from Settings -> Rename instead of editing versioned files.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <command> [options]

Manage SymbiOS rename and ignore rule sets.

Commands:
  get [--json]                    Print current rules (JSON object with --json)
  set [--audio TEXT] [--video TEXT] [--articles TEXT]
      [--track-ignore TEXT] [--duplicate-ignore TEXT]
      [--json-stdin] [--check] [--no-apply]
                                  Validate and write rename-rules.yml.
                                  --json-stdin reads field names from a JSON
                                  object on stdin. Omitted fields keep their
                                  current value. --check changes nothing.
  list                            Print rule names, one per line
  schema                          Print the field description as JSON
                                  (for generic WebUI form rendering)
  apply [--dry-run]               No consuming playbooks (rules are runtime
                                  reads); reports "Nothing to apply."

Rule text is Perl code passed to symbios-file-rename.pl. Keep it short and
review changes before saving; a broken rule affects the next import.

Exit codes:
  0  ok / unchanged
  1  technical error
  2  usage or validation error
EOF
}

# Runtime-only config: no playbook bakes these values into state.
f_managed_vars=""

if [[ -r /etc/bash/gaboshlib.include ]]
then
  # shellcheck disable=SC1091
  source /etc/bash/gaboshlib.include
fi
g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1090
source "$g_symbios_dir/symbios-lib.sh"
# shellcheck disable=SC1091
source "$g_symbios_dir/symbios-settings-lib.sh"

g_rename_config_file="rename-rules.yml"
f_fields="audio video articles track_ignore duplicate_ignore"

# Shipped defaults. They are returned whenever the config file or a key is
# missing, so a fresh host behaves like the legacy rule files without needing
# a separate seeded config file.
function f_default_rule {
  local f_name="$1"
  case "${f_name}" in
    audio)
      cat <<'RULE_EOF'
s/[^a-zA-Z0-9_\.]/_/g; s/^\./_/; s/_+/_/g; s/cover.jpeg/cover.jpg/ig;
RULE_EOF
      ;;
    video)
      cat <<'RULE_EOF'
s/^Fernsehfilme_und_Serien_-_Serien-//;
s/-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]\.mp4$/.mp4/;
s/Peaky Blinders Gangs Birmingham/Peaky Blinders Gangs Of Birmingham/;
s/Fernsehfilme_und_Serien_-_Serien-Diener_des_Volkes_\[(..).+$/Diener Des Volkes S01E$1.mp4/;
s/^1080_strangerthings_/Stranger Things /;
s/The Handmaid.s Tale/Handmaids Tale/;
s/PSI_Factor - Es Geschieht Jeden Tag/PSI Factor – Es geschieht jeden Tag/;
s/PSI - Factor - Es - Geschieht - Jeden - Tag/PSI Factor – Es geschieht jeden Tag/;
s/...-andromedaxvid-/Andromeda /;
s/awa-andromeda/Andromeda /;
s/gtvg-am.xvid./Andromeda /;
s/utopia-andromeda./Andromeda /;
s/Fkktv - Andromeda - /Andromeda /;
s/isd-andromedadxvid-/Andromeda /;
s/s-batman-/Batman /;
s/SledgeHammer/Sledge Hammer/g;
s/ \! / /g;
s/-id-_[0-9][0-9][0-9][0-9][0-9]_/ /;
s/-id-_[0-9][0-9][0-9][0-9]_/ /;
s/Bbajnkdjna72koa/Black Mirror S/;
s/Outer.Limits...Die.unbekannte.Dimension/Outer Limits - Die unbekannte Dimension/i;
s/OuterLimits...Die.unbekannte.Dimension/Outer Limits - Die unbekannte Dimension/i;
s/Outer.Limits.Die.unbekannte.Dimension/Outer Limits - Die unbekannte Dimension/i;
s/OuterLimits.S/Outer Limits - Die unbekannte Dimension S/i;
s/Bbajnkdjna72koa030[0-9].//;
s/^uni.720.sum.0[1-5].//;
s/\[//g;
s/\]//g;
s/^uni.720.sum.06./Unser Universum /;
s/un.uni.raets.men.1.0[0-4].1\./Unser Universum s08E/;
s/un.uni.raets.men.2.0[0-6].1\./Unser Universum s09E/;
s/Un Uni Raets Men 2 01 2 /Unser Universum s09E/;
s/Un Uni Raets Men 2 0[1-6] 2 /Unser Universum s09E/;
s/Mr.Mercedes.S0..Complete.German.720p.WebHD.x264-AIDA.//;
s/Lucifer.S0..Complete.German.720p.WebHD.x264-AIDA.//;
s/S02.Complete.German.DD51.DL.1080p.NetflixHD.x264-4SJ.4sj-tmln-1080p-//;
s/Aktex/Akte X/;
s/^fkktv-magnumhdtv-/Magnum /;
s/tvr-mnie-/my name is earl/;
s/Bettercallsaul/Better Call Saul/;
s/Bettercallsau/Better Call Saul/;
s/^Mr.Robot.S01.-.S02.COMPLETE.GERMAN.5.1.DL.DTS.720p.BDRiP.x264-TvR-/ /;
s/^Black.Sails.S03.GERMAN.DUBBED.DL.720p.BluRay.x264-TVP-/ /;
s/-idtv-parksandrecreation_/ /;
s/-Parks.and.Recreation./ /;
s/-tvp-parksrecreation-/ /;
s/^shell.sac.720-/ /;
s/^tvp-shameless/Shameless/;
s/^Skins.S01.-.S07.German.DD20.Synced.DL.720p.iTunesHD.AVC-TVS-/ /;
s/^Suits.S01.-.S05.Complete.German.DL.720p.BluRay.x264-Scene-/ /;
s/tvs-avsed-dd51-dl-7p-azhd-x264-/Ash vs Evil Dead S0/;
s/DBG/Gummibärenbande /;
s/senation-ashvsevil./Ash vs Evil Dead /;
s/Walkingdead/Walking Dead/;
s/wakin.dead/Walking Dead/;
s/gtvg-sv.720p./Smallville /;
s/Band - Of - Brothers/Band Of Brothers/;
s/rmx-smallville-dd20-dl-7p-bd-x264-9/Smallville S09E/;
s/rmx-smallville-dd20-dl-7p-bd-x264-9/Smallville S09E/;
s/tvs-smallville-dd20-ded-7p-hddvd-x264-5/Smallville S05E/;
s/tvs-smallville-dd20-ded-7p-ituneshd-avc-3/Smallville S03E/;
s/tvs-smallville-dd20-ded-dl-hddvd-x264-5/Smallville S05E/;
s/tvs-smallville-dd20-dl-7p-bd-x264-9/Smallville S09E/;
s/tvs-smallville-dl-dd20-ded-hddvd-x264-6/Smallville S06E/;
s/tvp-smallville-/Smallville /;
s/Tvs - Smallville - Dd20 - Ded - 7p - Ituneshd - Avc - 4/Smallville S04E/;
s/^tvr-//;
s/^tv4a-//;
s/^rsg-//;
s/^Seaquest - 2032/Seaquest/;
s/^Seaquest - Dsv/Seaquest/;
s/^Seaquestdsv/Seaquest/;
s/The Kelly Family/Kelly Family/;
s/Black - Sails/Black Sails/;
s/^STE/Star Trek Enterprise /;
s/DGB/Gummibärenbande/;
s/4sj-dgb-/Gummibärenbande /;
s/^Walkingdead/Walking Dead/;
s/^r-aktex./Akte X /;
s/^fkktv-xfiles1080-/Akte X /;
s/_/UNTERSEDERRICH/;
s/ Mp4Tmsf.+$//;
s/euhd-black-sails-/Black Sails /;
s/r-black.sails./Black Sails /;
s/^tvp-callsaul-/Better Call Saul /;
s/zzgtv-teh100-/100 /;
s/tvs-thu-dd51-ded-dl-7p-bd-x264-/100 /;
s/gtvg-twd.720p./Walking Dead /;
s/^STAR TREK DS9/Star Trek DS9/;
s/^gamethrones/Game Of Thrones/;
s/^g-gameofthrones/Game Of Thrones/;
s/^gtvg-got.720p/Game Of Thrones/;
s/^jajunge-got/Game Of Thrones/;
s/deli-fringex264-/Fringe /;
s/exp-fringex264-/Fringe /;
s/gtvg-fr.720p./Fringe /;
s/itn-fringe./Fringe /;
s/tvp-weeds-/Weeds /;
s/^Tcpa -//g;

s/-[0-9][0-9][0-9][0-9]-[0-9][0-9].[0-9][0-9].[0-9][0-9].[0-9][0-9]//;
s/-/ - /g;
s/ - - / -- /g;
unless ($_ =~ /^_$/) { s/_/ /g }
s/\&/_/g;
s/\,\,/\,/g;
unless ($_ =~ /\.ass/) {
 s/\....$/.mp4/;
 s/\.....$/.mp4/;
 s/ +\.mp4/.mp4/;
}
s/^ +//;
s/ \, /\, /g;
s/\./ /g;
s/ mp4 ass$/.mp4.ass/;
s/ ass$/.ass/;
s/ mp4$/.mp4/;
$_=uc(substr($_, 0,1)) . substr($_, 1);
s/( [a-z])/uc($1)/ge;
s/ The\./\, The\./;
s/ Der\./\, Der\./;
s/ Die\./\, Die\./;
s/ Das\./\, Das\./;
s/,,/,/g;
s/S([0-9][0-9])\.E([0-9][0-9])/S$1E$2/i;
s/S([0-9][0-9])E([0-9][0-9])/S$1E$2/i;
s/S([0-9][0-9]) E([0-9][0-9])/S$1E$2/i;
s/-S([0-9][0-9])E([0-9][0-9])-/ S$1E$2 /i;
s/- S([0-9][0-9])E([0-9][0-9]) -/ S$1E$2 /i;
s/S([0-9][0-9])E([0-9][0-9]) -/ S$1E$2 /i;
s/-  S([0-9][0-9])E([0-9][0-9])/ S$1E$2 /i;
s/-  S([0-9][0-9])E([0-9][0-9]) -/ S$1E$2 /i;
s/\(.............\)//;
s/ E([0-9][0-9]) / S01E$1 /i;
s/^tvp//i;
s/^Sof//i;

s/DVD9Rip.+$/.mp4/i;
s/ uncut\.mp4/.mp4/i;
s/Germa.+$/.mp4/i;
s/BDRip.+$/.mp4/i;
s/WEBRip.+$/.mp4/i;
s/BLURAYRiP.+$/.mp4/i;
s/dvdRip.+$/.mp4/i;
s/-burning-seri Es//i;
s/HDTV.+$/.mp4/i;
s/AC3.+$/.mp4/i;
s/HDRiP.+$/.mp4/i;
s/BDRiP.+$/.mp4/i;
s/xvid-sof.+$/.mp4/i;
s/xvid.+$/.mp4/i;
s/divx.+$/.mp4/i;
s/mpeg.+$/.mp4/i;
s/mpg.+$/.mp4/i;
s/kinox To.+$/.mp4/i;
s/WS -SOFsully.+$/.mp4/i;
s/WS -SOF.+$/.mp4/i;
s/1080p.+$/.mp4/i;
s/720p.+$/.mp4/i;
s/480p.+$/.mp4/i;
s/M4XD0ME.+$/.mp4/i;
s/Markers\.mp4$/.mp4/i;
s/Markes\.mp4$/.mp4/i;
s/BB\.mp4$/.mp4/i;
s/Utopiads//g;
s/Utopia-ds-//g;
s/Utopiasimpsons//g;
s/cfd//ig;
s/itg//ig;
s/zzgtv//ig;
s/Ger Dub//ig;
s/^Bud Spencer Und Terence Hill 19.. //i;
s/^Bud Spencer 19.. //i;
s/^Heinz Erhardt //i;
s/^Monty Phytons //i;
s/^Monty Pythons //i;
s/^Cheech Und Chong . //i;

s/Teil([0-9])/Teil $1/;

s/ Tuer/ Tür/g;
s/ Fuer/ Für/g;
s/uerde/ürde/g;
s/raeum/räum/g;
s/ Ueber/ Über/g;
s/ Entfuehrt/ Entführt/g;
s/ Rueckkehr/ Rückkehr/g;
s/lueh/lüh/g;
# Blümchen/Mauerblünchen
s/luemchen/lümchen/g;
s/ Zurueck/ Zurück/g;
# Fänger/Traumfänger
s/aenger/änger/g;
# Erlöser, lösen
s/oese/öse/g;
# Nadelöhr
s/oehr/öhr/g;
# Fälle, Grenzfälle, Sonderfälle
s/aelle/älle/g;
s/chuesse/chüsse/g;
s/chluessel/chlüssel/g;
s/aesslich/ässlich/g;
s/ Duerre/ Dürre/g;
s/ Fuss/ Fuß/g;
s/ Fuesse/ Füße/g;
s/uessel/üssel/g;
s/ Toedlich/ Tödlich/g;
s/oete/öte/g;
s/etruege/etrüge/g;
s/ewaehr/ewähr/g;
s/uegner/ügner/g;
s/ Faelle/ Fälle/g;
s/ Hoelle/ Hölle/g;
s/ Familiaer/ Familiär/g;
s/aeuber/äuber/g;
s/espraech/espräch/g;
s/ Ueber/ Über/g;
s/ueber/über/g;
s/oegel/ögel/g;
s/aeglich/äglich/g;
s/ruess/rüß/g;
s/ Gemaelde/ Gemälde/g;
s/aeger/äger/g;
s/ Aetzend/ Ätzend/g;
s/ Kuerbis/ Kürbis/g;
s/muell/müll/g;
s/ Muell/ Müll/g;
s/oehe/öhe/g;
s/efaehr/efähr/g;
s/rueder/rüder/g;
s/uenf/ünf/g;
s/woelf/wölf/;
s/efuehl/efühl/g;
s/aesche/äsche/g;
s/elaehmt/elähmt/g;
s/rosse/roße/g;
s/roess/röß/g;
s/choen/chön/g;
s/eschaeft/eschäft/g;
s/aerten/ärten/g;
s/moerd/mörd/g;
s/ Heiss/ Heiß/g;
s/aehre/ähre/g;
s/oerder/örder/g;
s/lueck/lück/g;
s/chueler/chüler/g;
s/oenig/önig/g;
# gräbt, Gräber
s/raeb/räb/g;
s/rwaehlt/rwählt/g;
s/aester/äster/g;
s/uehne/ühne/g;
s/boes/bös/g;
s/ Boes/ Bös/g;
s/uerger/ürger/g;
s/eruehmt/erühmt/g;
s/ergnuegung/ergnügung/g;
s/laest/läst/g;
s/ruebsal/rübsal/g;
s/chlaegt/chlägt/g;
s/Koepfchen/Köpfchen/g;
s/oeglich/öglich/g;
s/aengen/ängen/g;
s/loede/löde/g;
s/uerdig/ürdig/g;
s/aelzen/älzen/g;
s/ruetet/rütet/g;
s/aeltig/ältig/g;
s/ Aengst/ Ängst/g;
s/aedchen/ädchen/g;
s/errueckt/errückt/g;
s/muesier/müsier/g;
s/ Raeder/ Räder/g;
s/ Moechte/ Möchte/g;
s/ Wuete/ Wüte/g;
s/ Baer/ Bär/g;
s/baer/bär/g;
s/aeuptling/äuptling/g;
s/lueger/lüger/g;
s/eaechtet/eächtet/g;
s/aecheln/ächeln/g;
s/uengste/üngste/g;
s/waerts/wärts/g;
s/uetter/ütter/g;
s/uess/süß/g;
s/uende/ünde/g;
s/aeter/äter/g;
s/aetsel/ätsel/g;
s/osse/sße/g;
s/gross/groß/g;
s/roehn/röhn/g;
s/kuere/küre/g;
s/raegt/rägt/g;
s/aechste/ächste/g;
s/oennen/önnen/g;
s/uerge/ürge/g;
s/aende/ände/g;
s/ruefe/rüfe/g;
s/aempf/ämpf/g;
s/oetter/ötter/g;
s/chaerf/chärf/g;
s/luester/lüster/g;
s/ Aera/ Ära/g;
s/ Woelfe/ Wölfe/g;
s/schwoer/schwör/g;
s/aechte/ächte/g;
s/uenn/ünn/g;
s/aette/ätte/g;
s/Croß/Cross/g;
s/Luegen/Lügen/g;
s/Faeuste/Fäuste/g;

s/ ö/ Ö/g;
s/ ü/ Ü/g;
s/ ä/ Ä/g;
s/\,+/\,/g;

s/^Der (.+) (S[0-9][0-9]E[0-9][0-9])/$1, Der $2/;
s/^Die (.+) (S[0-9][0-9]E[0-9][0-9])/$1, Die $2/;
s/^Das (.+) (S[0-9][0-9]E[0-9][0-9])/$1, Das $2/;
s/^The (.+) (S[0-9][0-9]E[0-9][0-9])/$1, The $2/;

s/ Mp4 .+ DONE//;
s/ Avi .+ DONE//;

s/^\-//;
s/\- \-//g;
s/ \.mp4$/.mp4/;
s/\-\././g;
s/ +/ /g;
s/ \(\.mp4$/.mp4/;
s/ \- \- / -- /g;
#$_="$_" . "\.mp4" unless ($_ =~ /\.mp4/);

s/REPACK\.mp4$/.mp4/;

s/X - Men/X-Men/g;
s/^Itn - //;
s/Mkv - [0-9]+ - DONE//;
s/^Walking Dead /Walking Dead, The /;
s/^Wakin Dead /Walking Dead, The /;

s/^Rsg - Utd/Under The Dome/;
s/^Underthedome/Under The Dome/;

s/Tvr - Lost /Lost /g;
s/^Fallingskies/Falling Skies/;
s/ DL.mp4$/.mp4/;
s/^Rsg - Falling - Skies/Falling Skies/;
s/^Rsg - //;

# episodentitel entfernen?
#s/ (S[0-9][0-9]E[0-9][0-9]).+\.mp4/ $1.mp4/;

s/, The//;

s/The Expanse/Expanse/;
s/UNCUT WEB//;

s/ 72 Web.+/\.mp4/;
s/^Tvr - //;
s/ 72 - Pret//;
s/A - Team/A-Team/g;
s/^R - Shamelessus/Shameless/;
s/^R - Shameles/Shameless/;
s/Shamelesss/Shameless/;
s/ 720\.mp4$/.mp4/;
s/UNTERSEDERRICH/_/;
s/^_// unless ($_ =~ /^_$/);
s/3d.mp4$/3D.mp4/;
s/3D.mp4$/3D SBS.mp4/;
s/ COMPLETE.mp4$/.mp4/;
s/\(([0-9][0-9][0-9][0-9])\)/$1/g;
s/HD Stream Hd - Streams Org//;
s/ - Id - 14755//;
s/Sledge - Hammer/Sledge Hammer/;
s/Sledge_Hammer/Sledge Hammer/;
s/Sledge HammerS/Sledge Hammer S/;
s/ DTV\.mp4/.mp4/;
s/Junip - Punisher/Marvels The Punisher/;
s/ 1080 - Hdr//;
s/Marvel's/Marvels/g;
s/ Sd\.mp4/.mp4/;
s/Haelt/Hält/;
s/S H I E L D/SHIELD/;
s/Simposns/Simpsons/;
s/Supernatural.2005/Supernatural/g;
s/ - [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].mp4/.mp4/;
s/Star_trek/Star Trek/;
s/Mayans - M - C /Mayans M C /;
s/Star - Trek - /Star Trek /;
s/Abbott - Elementary /Abbott Elementary /;
s/American_Horror Story /American Horror Story /;
s/Ghost Whisperer S0/Ghost Whisperer Stimmen Aus Dem Jenseits S0/;
s/ - YouTube.mp4/.mp4/;
s/ Official Music Video.mp4/.mp4/;
s/ - Staffel (\d+) \((\d+) \d+\)/sprintf(" S%02dE%02d", $1, $2)/e;
s/ \((\d+) \d+\)/sprintf(" S01E%02d", $1)/e;
RULE_EOF
      ;;
    articles)
      cat <<'RULE_EOF'
if (/^the_/) {
 s/^the_//;
 s/\./_the./;
}
if (/^der_/) {
 s/^der_//;
 s/\./_der./;
}
if (/^die_/) {
 s/^die_//;
 s/\./_die./;
}
if (/^das_/) {
 s/^das_//;
 s/\./_das./;
}
if (/^The /) {
 s/^The //;
 s/\./ The./;
}
if (/^Der /) {
 s/^Der //;
 s/\./ Der./;
}
if (/^Die /) {
 s/^Die //;
 s/\./ Die./;
}
if (/^Das /) {
 s/^Das //;
 s/\./ Das./;
}


RULE_EOF
      ;;
    track_ignore)
      cat <<'RULE_EOF'
#
# Ignore-Liste für für Tracknummernüberprüfung
# Syntax: Künstlername.+Albumname
#
Doors, The.+O.S.T
Finntroll.+10th Anniversary Live
Hammerhai.+Erledigt
Hammerhai.+Schlägt zurück
Urinstein.+Angepisst
Urinstein.+Der Ausbeiner
Urinstein.+Die spontane Jubiläums-EP
Urinstein.+Kettentrecker Attäck
Urinstein.+Live in Oldenburg
Urinstein.+Maxi-Halz
Urinstein.+Saufpack
Urinstein.+Songs für von hinten
Urinstein.+The X-Mas Massacre
Urinstein.+Vitabuerlecithin
Velvet Underground, The.+O.S.T
L´Ham de Foc.+U-
Baffdecks.+Vergessene Träume
Shantalla.+Seven Evenings, Seven Mornings
Jethro Tull.+Live Montreux Jazz Festival, Julio 2003
Brobdingnagian Bards.+The Holy Grail Of Irish Drinking Songs
Rum Runner.+In Guns At Cyrano´s
Ski-King.+Devil In Disguise
Jolly Rogers.+Loose Cannons CD2
Van Langen.+Ales umb der holden Frouwen Minne
Combichrist.+Today We Are All Demons
Cumulo Nimbus.+Schattenjäger
Mons Lvnae.+Lotvs
Тролль Гнёт Ель - [Troll´ GnjotJel´].+Лабиринт Троллей - [Labirint Trollej]
RULE_EOF
      ;;
    duplicate_ignore)
      cat <<'RULE_EOF'
Aeternam
Amadian
Ambehr
Beatles, The
Blaggards
Clovers, The
Drovers, The
Parcel O´ Rogues
Peelers, The
Punkles, The
Scythian
ShamRocks
Taranus
Taranu
Hamradun
Hamardun
RULE_EOF
      ;;
  esac
}

# Read the stored config as JSON. A missing file is an empty object; a broken
# file is a technical error (never silently fall back to defaults).
function f_read_config {
  local f_path="${g_config_dir}/${g_rename_config_file}"
  local f_out
  [[ -f "${f_path}" ]] || { printf '%s' '{}'; return 0; }
  f_out="$("${g_ss_dir}/symbios-config.py" --config-dir "${g_config_dir}" \
    --file "${g_rename_config_file}" get --json 2>&1)" \
    || f_ss_fail_technical "Cannot read ${g_rename_config_file}: ${f_out}"
  printf '%s' "${f_out}"
}

# Effective values: stored string wins, missing/non-string key uses the
# shipped default. The WebUI therefore always shows a complete form.
function f_effective_json {
  local f_cfg
  f_cfg="$(f_read_config)"
  jq -nc \
    --argjson cfg "${f_cfg}" \
    --arg audio "$(f_default_rule audio)" \
    --arg video "$(f_default_rule video)" \
    --arg articles "$(f_default_rule articles)" \
    --arg track_ignore "$(f_default_rule track_ignore)" \
    --arg duplicate_ignore "$(f_default_rule duplicate_ignore)" \
    'def stored($k; $d):
       if ($cfg | type) == "object" and ($cfg | has($k))
          and (($cfg[$k] | type) == "string")
       then $cfg[$k] else $d end;
     {
       audio: stored("audio"; $audio),
       video: stored("video"; $video),
       articles: stored("articles"; $articles),
       track_ignore: stored("track_ignore"; $track_ignore),
       duplicate_ignore: stored("duplicate_ignore"; $duplicate_ignore)
     }'
}

f_command="${1:-}"
case "${1:-}" in
  -h|--help|"")
    f_usage
    exit 0
    ;;
  get|set|schema)
    shift
    ;;
  list|apply)
    shift
    ;;
  *)
    echo "Unknown command: ${1}" >&2
    f_ss_fail_usage
    ;;
esac

case "${f_command}" in
  get)
    if [[ "${1:-}" == "--json" ]]
    then
      shift
      [[ $# -eq 0 ]] || f_ss_fail_usage
      f_effective_json
      exit 0
    fi
    [[ $# -eq 0 ]] || f_ss_fail_usage
    f_values="$(f_effective_json)"
    for f_key in ${f_fields}
    do
      printf '=== %s ===\n' "${f_key}"
      jq -r --arg f_key "${f_key}" '.[$f_key] // ""' <<<"${f_values}"
    done
    exit 0
    ;;

  schema)
    [[ $# -eq 0 ]] || f_ss_fail_usage
    cat <<'EOF'
{"fields":[
  {"name":"audio","type":"multiline","label":"Audio rename rules",
   "required":false,"default":"","secret":false,"group":"Rename rules",
   "help":"Perl substitutions applied to staged audio and audiobook names before sorting."},
  {"name":"video","type":"multiline","label":"Video rename rules",
   "required":false,"default":"","secret":false,"group":"Rename rules",
   "help":"Perl substitutions applied to incoming and archived video names."},
  {"name":"articles","type":"multiline","label":"Article rename rules",
   "required":false,"default":"","secret":false,"group":"Rename rules",
   "help":"Perl rules moving leading articles to the end of movie names."},
  {"name":"track_ignore","type":"multiline","label":"Track-check ignore list",
   "required":false,"default":"","secret":false,"group":"Audit ignore lists",
   "help":"One grep pattern per line for albums whose track numbers are intentionally unusual."},
  {"name":"duplicate_ignore","type":"multiline","label":"Duplicate-ignore list",
   "required":false,"default":"","secret":false,"group":"Audit ignore lists",
   "help":"One grep pattern per line for known duplicate artist names the audit ignores."}
]}
EOF
    exit 0
    ;;

  list)
    [[ $# -eq 0 ]] || f_ss_fail_usage
    for f_key in ${f_fields}
    do
      printf '%s\n' "${f_key}"
    done
    exit 0
    ;;

  apply)
    f_ss_apply_cmd "$@"
    exit $?
    ;;
esac

# --- subcommand: set -----------------------------------------------------------

f_check="no"
f_json_stdin="no"
for f_key in ${f_fields}
do
  printf -v "f_val_${f_key}" '%s' ""
  printf -v "f_given_${f_key}" '%s' "no"
done

while [[ $# -gt 0 ]]
do
  case "$1" in
    --check)
      f_check="yes"
      shift
      ;;
    --no-apply)
      g_ss_no_apply="yes"
      shift
      ;;
    --json-stdin)
      f_json_stdin="yes"
      shift
      ;;
    --audio|--video|--articles|--track-ignore|--duplicate-ignore)
      [[ $# -ge 2 ]] || f_ss_fail_usage
      f_key="${1#--}"
      f_key="${f_key//-/_}"
      printf -v "f_val_${f_key}" '%s' "$2"
      printf -v "f_given_${f_key}" '%s' "yes"
      shift 2
      ;;
    -h|--help)
      f_usage
      exit 0
      ;;
    *)
      echo "Unknown option for set: $1" >&2
      f_ss_fail_usage
      ;;
  esac
done

f_given_any="no"
for f_key in ${f_fields}
do
  f_ref="f_given_${f_key}"
  [[ "${!f_ref}" == "yes" ]] && f_given_any="yes"
done

if [[ "${f_json_stdin}" == "yes" && "${f_given_any}" == "yes" ]]
then
  f_ss_fail_validation "Use either --json-stdin or field options, not both"
fi

if [[ "${f_json_stdin}" == "yes" ]]
then
  f_input="$(cat)"
  jq -e 'type == "object"' <<<"${f_input}" >/dev/null 2>&1 \
    || f_ss_fail_validation "stdin must hold a JSON object"
  f_unknown="$(jq -r --argjson allowed '["audio","video","articles","track_ignore","duplicate_ignore"]' \
    'keys - $allowed | .[]' <<<"${f_input}")"
  [[ -z "${f_unknown}" ]] \
    || f_ss_fail_validation "Unknown field(s): ${f_unknown//$'\n'/, }"
  for f_key in ${f_fields}
  do
    jq -e --arg f_key "${f_key}" 'has($f_key)' <<<"${f_input}" >/dev/null 2>&1 || continue
    jq -e --arg f_key "${f_key}" '.[$f_key] | type == "string"' <<<"${f_input}" >/dev/null 2>&1 \
      || f_ss_fail_validation "${f_key} must be a string"
    printf -v "f_val_${f_key}" '%s' "$(jq -r --arg f_key "${f_key}" '.[$f_key]' <<<"${f_input}")"
    printf -v "f_given_${f_key}" '%s' "yes"
  done
fi

# Build one JSON merge object with jq so multiline Perl code and quotes stay
# intact (no eval, no hand-written JSON escaping).
f_merge='{}'
for f_key in ${f_fields}
do
  f_ref="f_given_${f_key}"
  [[ "${!f_ref}" == "yes" ]] || continue
  f_ref="f_val_${f_key}"
  f_merge="$(jq -c --arg f_key "${f_key}" --arg f_val "${!f_ref}" \
    '. + {($f_key): $f_val}' <<<"${f_merge}")" \
    || f_ss_fail_technical "Cannot build rule merge JSON"
done

if [[ "${f_merge}" == "{}" ]]
then
  f_ss_result "unchanged" "rename-rules" "${f_check}"
else
  f_flags=()
  [[ "${f_check}" == "yes" ]] && f_flags+=(--check)
  f_out="$(printf '%s' "${f_merge}" \
    | "${g_ss_dir}/symbios-config.py" --config-dir "${g_config_dir}" \
      --file "${g_rename_config_file}" merge "${f_flags[@]}" 2>&1)" \
    || f_ss_fail_technical "Cannot write ${g_rename_config_file}: ${f_out}"
  f_ss_result "${f_out}" "rename-rules" "${f_check}"
fi

f_ss_finish
exit $?
