# Bash: an erasure-coded pool for the media library, as RBD's data pool
# (Ceph 20.2). Run on a node with the admin keyring; harmless to run again.
#
# Each object becomes 4 parts and 2 parity parts, one per disk, two disks on
# each of the three nodes: any 4 of the 6 are enough. So two thirds of the
# space is usable, and a whole node or any two disks can go. There is no
# fourth node to re-make the parts on, so a node that's gone for good leaves
# no margin until it's replaced.
#
# RBD keeps each volume's index in a replicated pool, and without it the data
# is no use. That pool needs 3 copies: with 2, the wrong two disks took part of
# it along (media-pool-test, 2026-12-31).
#
# min_size 4: keep serving and writing with a node down (the weekly update).
# The placement rule is a plain one written by hand: what `ceph osd
# erasure-code-profile` can make for two parts per host (crush-osds-per-
# failure-domain) is a newer kind that kernel clients may not know.
{ pool, pgs ? 64 }: /* bash */ ''
  if ! ceph osd crush rule ls | grep -qx ec_two_per_host; then
    d=$(mktemp -d)
    ceph osd getcrushmap -o $d/old 2>/dev/null
    crushtool -d $d/old -o $d/map
    id=$(( $(grep -oP '^\s+id \K[0-9]+' $d/map | sort -n | tail -1) + 1 ))
    cat >> $d/map <<RULE
  rule ec_two_per_host {
    id $id
    type erasure
    step set_chooseleaf_tries 5
    step set_choose_tries 100
    step take default
    step choose indep 3 type host
    step choose indep 2 type osd
    step emit
  }
  RULE
    crushtool -c $d/map -o $d/new
    # Every placement must find six disks, or the rule isn't loaded.
    bad=$(crushtool -i $d/new --test --rule $id --num-rep 6 --min-x 0 --max-x 9999 --show-bad-mappings)
    [ -z "$bad" ] || { echo "ec_two_per_host can't place everything" >&2; exit 1; }
    ceph osd setcrushmap -i $d/new
    rm -r $d
  fi
  ceph osd erasure-code-profile get ec42 >/dev/null 2>&1 \
    || ceph osd erasure-code-profile set ec42 k=4 m=2 crush-failure-domain=osd stripe_unit=16K
  if ! ceph osd pool ls | grep -qx ${pool}; then
    ceph osd pool create ${pool} ${toString pgs} ${toString pgs} erasure ec42 ec_two_per_host
    ceph osd pool set ${pool} allow_ec_overwrites true
    ceph osd pool set ${pool} allow_ec_optimizations true
    ceph osd pool set ${pool} min_size 4
    ceph osd pool application enable ${pool} rbd
  fi
''
