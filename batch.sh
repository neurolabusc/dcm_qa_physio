#!/bin/bash

# Fail if anything not planned to go wrong, goes wrong
set -eu

PS4="Running: "

# Test if command exists.
exists() {
    test -x "$(command -v "$1")"
}

#exenam is executable
# we assume it is in the users path
# however, this could be set explicitly, e.g.
#  exenam="/Users/rorden/Documents/cocoa/dcm2niix/console/dcm2niix" batch.sh
exenam=${examnam:-dcm2niix}

#basedir is folder with "Ref" and "In" subfolders.
# we assume it is the same same folder as the script
# however, this could be set explicitly, e.g.
#   basedir="/Users/rorden/dcm_qa" batch.sh
if [ -z ${basedir:-} ]; then
    basedir="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
fi

#### no need to edit subsequent lines

#folder paths
indir=${basedir}/In
outdir=${basedir}/Out
refdir=${basedir}/Ref
flags='-b y -z n -f %p_%s'
kCMRRKEY='CMRRMeasurementUUID'

help_message="usage: batch.sh -i <in dir> -o <out dir> -r <ref dir> -f <dcm2niix flags>\n
default in dir : ${indir}\n
default out dir: ${outdir}\n
default ref dir: ${refdir}\n
default dcm2niix flags: ${flags}"

while getopts i:o:r:f:h option
do 
    case "${option}"
        in
        i)indir=${OPTARG};;
        o)outdir=${OPTARG};;
        r)refdir=${OPTARG};;
        f)flags=${OPTARG};;
        h)echo -e ${help_message}
          exit 1;;
        ?)echo -e ${help_message}
          exit 1;;
    esac
done

# Check inputs.
exists $exenam ||
    {
        echo >&2 "I require $exenam but it's not installed.  Aborting."
        exit 1
    }

if [ ! -d "$indir" ]; then
 echo "Error: Unable to find $indir"
 exit 1
fi

if [ ! -d "$refdir" ]; then
 echo "Error: Unable to find $refdir"
 exit 1
fi

if [ ! -d "$outdir" ]; then
 mkdir ${outdir}
fi

if [ ! -z "$(ls $outdir)" ]; then
 echo "Cleaning output directory: $outdir"
 rm ${outdir}/*
fi

# Convert images.
set -x
$exenam ${flags} -o "$outdir" "$indir"
set +x

# CMRRMeasurementUUID is emitted only under -ba n. Convert the sanitized CMRR
# fixture under each remaining -ba mode so both suppression paths are pinned, not
# just the default one; the filename prefixes keep the passes from colliding.
# The same UUID leads sWipMemBlock.tFree: -ba y also redacts it from WipMemBlock,
# while -ba o keeps WipMemBlock verbatim by design.
uuiddir=${indir}/9_cmrr_physio_uuid
if [ -d "$uuiddir" ]; then
  set -x
  $exenam -b y -z n -ba n -f uuid_%p_%s -o "$outdir" "$uuiddir"
  $exenam -b y -z n -ba o -f pii_%p_%s -o "$outdir" "$uuiddir"
  set +x
  # Assert the gate directly rather than trusting the Ref diff alone. Count the
  # matches: "any one file has it" would pass on a partial regression.
  nWant=$(ls "$outdir"/uuid_*.json | wc -l | tr -d ' ')
  nHave=$(grep -l "$kCMRRKEY" "$outdir"/uuid_*.json | wc -l | tr -d ' ')
  [ "$nHave" = "$nWant" ] ||
      { echo "FAIL: CMRRMeasurementUUID in $nHave of $nWant -ba n sidecars"; exit 1; }
  if grep -l "$kCMRRKEY" "$outdir"/pii_*.json "$outdir"/cmrr_*.json 2>/dev/null | grep . ; then
      echo "FAIL: CMRRMeasurementUUID present in a -ba y / -ba o sidecar"; exit 1
  fi
  # -ba y must also drop the value, not just the key: the same UUID leads tFree.
  if grep -l "$(grep -ho '[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}' "$outdir"/uuid_*.json | head -1)" "$outdir"/cmrr_*.json 2>/dev/null | grep . ; then
      echo "FAIL: measurement UUID still present in a -ba y sidecar (WipMemBlock)"; exit 1
  fi
fi

# Validate JSON.
exists python &&
    {
        printf "\n\n\nValidating JSON files.\n\n\n"
        for file in $outdir/*.json; do
            echo -n "$file "
            ! python -m json.tool "$file" > /dev/null || echo " --  Valid."
        done
        printf "\n\n\n"
    }

#remove macOS hidden files if they exist
dsstore=${refdir}/.DS_Store
[ -e $dsstore ] && rm "$dsstore"
dsstore=${outdir}/.DS_Store
[ -e "$dsstore" ] && rm "$dsstore"

#check differences

set -x
diff -x '.*' -x '*.tsv.gz' -br "$refdir" "$outdir" -I ConversionSoftwareVersion -I BidsGuess
set +x
# gzip bytes depend on the zlib build: compare physio content, not compressed bytes.
for f in "$refdir"/*.tsv.gz "$outdir"/*.tsv.gz; do
    b=$(basename "$f")
    [[ -f "$refdir/$b" && -f "$outdir/$b" ]] || { echo "Only in one of Ref/Out: $b"; exit 1; }
    cmp -s <(gzip -dc "$refdir/$b") <(gzip -dc "$outdir/$b") || { echo "Physio content differs: $b"; exit 1; }
done

