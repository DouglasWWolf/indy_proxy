#
#  This is used to set a specific byte of a file to 0. We do this because some sensor-modules
#  have "bad bits" in SMEM that cannot be set to 1.
#
clear_byte()
{
    local file=$1
    local offset=$(($2))
    dd if=/dev/zero of="$file" bs=1 seek="$offset" count=1 conv=notrunc status=none
}

file=$1
clear_byte $file 0x23
