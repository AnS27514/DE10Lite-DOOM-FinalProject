# l5_load.tcl - load firmware / WAD images into SDRAM through the Virtual-JTAG loader (hw/jtag_loader.py).
#
#   quartus_stp -t l5_load.tcl [options]            real board (USB-Blaster)
#   quartus_sh  -t l5_load.tcl --dry-run [options]  no board: pure-Tcl model of the loader device
#
# Normally started by tools/l5_load.ps1 (it reads config/memmap.json and stages ASCII-only paths).
#
# Options
#   --load <file> <addr>      write <file> at byte address <addr> (repeatable, in order)
#   --go                      after the last --load: write BOOT_GO to the scratch CSR (BIOS jumps to fw_base)
#   --no-handshake            do not wait for BOOT_READY in the scratch CSR before writing
#   --status                  print STATUS only
#   --dump <addr> <nwords>    read words through JTAG and print them
#   --scratch <addr>          scratch CSR byte address (default 0xf0000004; ps1 passes the memmap value)
#   --ready <val> --goval <val>   hand-off words (defaults 0xB0070001 / 0xB00700A0, see hw/jtag_loader.py)
#   --ready-timeout <sec>     wait for BOOT_READY (default 120)
#   --chunk-words <n>         words per DR scan (default 1024 = 32768 bit; see "to be measured on L5")
#   --hardware <name>         JTAG cable name (default: first "USB-Blaster*")
#   --instance <n>            sld_virtual_jtag instance index (default 0)
#   --dry-run                 emulate the device in Tcl
#   --selftest                (dry-run helper) generate two small random images instead of reading --load files
#   --dry-run-corrupt         (dry-run) flip one bit on the emulated JTAG line: the CRC check must fail
# Exit code 0 = everything requested succeeded (including CRC32 match per image), 1 = error.
#
# Protocol: see hw/jtag_loader.py header.  DR hex strings follow quartus_stp: the string is a number whose least
# significant bit is the FIRST bit shifted (confirmed by the quartus_stp help text example "11" = 010001, LSB first);
# a first STATUS read whose magic is wrong stops the run, which also catches a bit-order mistake.

if {[info exists quartus(args)]} { set ARGS $quartus(args) } else { set ARGS $::argv }

array set IR {NOP 0 SETADDR 1 WRITE 2 READ 3 STATUS 4 CTRL 5 RDREQ 6}
set MAGIC 0x4A4C4431
set opt(dry) 0
set opt(selftest) 0
set opt(corrupt) 0
set opt(go) 0
set opt(handshake) 1
set opt(status) 0
set opt(scratch) 0xf0000004
set opt(ready) 0xB0070001
set opt(goval) 0xB00700A0
set opt(ready_timeout) 120
set opt(chunk) 1024
set opt(hw) ""
set opt(inst) 0
set loads {}
set dumps {}

proc fail {msg} { puts stderr "l5_load: ERROR: $msg"; exit 1 }
proc info_ {msg} { puts "l5_load: $msg" }

set i 0
while {$i < [llength $ARGS]} {
    set a [lindex $ARGS $i]
    switch -- $a {
        --dry-run          { set opt(dry) 1 }
        --selftest         { set opt(selftest) 1 }
        --dry-run-corrupt  { set opt(corrupt) 1 }
        --go               { set opt(go) 1 }
        --no-handshake     { set opt(handshake) 0 }
        --status           { set opt(status) 1 }
        --load             { lappend loads [list [lindex $ARGS [expr {$i+1}]] [lindex $ARGS [expr {$i+2}]]]; incr i 2 }
        --dump             { lappend dumps [list [lindex $ARGS [expr {$i+1}]] [lindex $ARGS [expr {$i+2}]]]; incr i 2 }
        --scratch          { set opt(scratch) [lindex $ARGS [incr i]] }
        --ready            { set opt(ready) [lindex $ARGS [incr i]] }
        --goval            { set opt(goval) [lindex $ARGS [incr i]] }
        --ready-timeout    { set opt(ready_timeout) [lindex $ARGS [incr i]] }
        --chunk-words      { set opt(chunk) [lindex $ARGS [incr i]] }
        --hardware         { set opt(hw) [lindex $ARGS [incr i]] }
        --instance         { set opt(inst) [lindex $ARGS [incr i]] }
        default            { fail "unknown option $a" }
    }
    incr i
}
if {$opt(chunk) < 1 || $opt(chunk) > 65536} { fail "--chunk-words out of range" }
if {$opt(corrupt) && !$opt(dry)} { fail "--dry-run-corrupt needs --dry-run" }
if {$opt(selftest) && !$opt(dry)} { fail "--selftest needs --dry-run" }

# ---------------------------------------------------------------------------------------------------------------------
# hex <-> words (DR value = integer, word 0 in the least significant 32 bits)
# ---------------------------------------------------------------------------------------------------------------------
proc words2hex {words} {
    set parts {}
    foreach w [lreverse $words] { lappend parts [format %08x [expr {$w & 0xFFFFFFFF}]] }
    return [join $parts ""]
}
proc hex2words {hex n} {
    set hex [string tolower $hex]
    if {[string match 0x* $hex]} { set hex [string range $hex 2 end] }
    set hex [string range [string repeat 0 [expr {8*$n}]]$hex end-[expr {8*$n-1}] end]
    set out {}
    for {set k 0} {$k < $n} {incr k} {
        set hi [expr {8*($n-$k)-1}]
        scan [string range $hex [expr {$hi-7}] $hi] %x w
        lappend out [expr {$w & 0xFFFFFFFF}]
    }
    return $out
}
# bytes (little endian words) -> DR hex for a chunk: highest word first, each word big endian
proc bytes2hex {chunk} {
    binary scan $chunk iu* words
    binary scan [binary format I* [lreverse $words]] H* hex
    return $hex
}

# ---------------------------------------------------------------------------------------------------------------------
# Backends: real (quartus_stp) and dry-run model
# ---------------------------------------------------------------------------------------------------------------------
namespace eval emu {
    variable ir 0
    variable addr 0
    variable crc 0
    variable count 0
    variable wb_err 0
    variable ovf 0
    variable underrun 0
    variable rdq {}
    variable mem
    variable nwritten 0
    variable corrupted 0
    variable go_seen 0
    array set mem {}
}
proc emu::pattern {wadr} { return [expr {($wadr * 2654435761) & 0xFFFFFFFF}] }
proc emu::dr {nbits hex} {
    variable ir; variable addr; variable crc; variable count; variable wb_err; variable ovf; variable underrun
    variable rdq; variable mem; variable corrupted; variable go_seen; variable nwritten
    global opt MAGIC
    set n [expr {$nbits / 32}]
    set words [hex2words $hex $n]
    set out [lrepeat $n 0]
    switch -- $ir {
        1 { set addr [expr {[lindex $words 0] & ~3}] }
        2 {
            foreach w $words {
                if {$opt(corrupt) && !$corrupted && $nwritten == 5} { set w [expr {$w ^ 0x00010000}]; set corrupted 1 }
                set mem([expr {$addr >> 2}]) $w
                set crc [zlib crc32 [binary format iu $w] $crc]
                incr count; incr nwritten
                if {$addr == [expr {$opt(scratch)}] && $w == [expr {$opt(goval)}]} { set go_seen 1 }
                set addr [expr {($addr + 4) & 0xFFFFFFFF}]
            }
        }
        3 {
            set out {}
            foreach w $words {
                if {[llength $rdq]} { lappend out [lindex $rdq 0]; set rdq [lrange $rdq 1 end] } else { lappend out 0xDEADC0DE; set underrun 1 }
            }
        }
        4 {
            set flags [expr {(($wb_err ? 2 : 0) | ($ovf ? 4 : 0) | ($underrun ? 8 : 0)) | (1 << 8)}]
            set st [list $MAGIC $flags $count $crc $addr 0 0 0]
            set out [lrange [concat $st [lrepeat $n 0]] 0 [expr {$n-1}]]
        }
        5 {
            set w [lindex $words 0]
            if {$w & 1} { set crc 0; set count 0; set wb_err 0 }
            if {$w & 2} { set ovf 0; set underrun 0 }
        }
        6 {
            set cnt [lindex $words 0]
            for {set k 0} {$k < $cnt} {incr k} {
                set wa [expr {$addr >> 2}]
                if {[info exists mem($wa)]} { lappend rdq $mem($wa) } elseif {$addr == [expr {$opt(scratch)}]} { lappend rdq [expr {$opt(ready)}] } else { lappend rdq [pattern $wa] }
                set addr [expr {($addr + 4) & 0xFFFFFFFF}]
            }
        }
    }
    return [words2hex $out]
}

proc be_open {} {
    global opt
    if {$opt(dry)} { info_ "DRY RUN: using the Tcl device model (no JTAG hardware touched)"; return }
    set hw $opt(hw)
    if {[catch {get_hardware_names} hws]} { fail "no JTAG hardware found (cable not connected, driver missing, or Programmer still holds it): $hws" }
    if {$hw eq ""} {
        foreach h $hws { if {[string match "USB-Blaster*" $h]} { set hw $h; break } }
    }
    if {$hw eq ""} { fail "no USB-Blaster found (found: $hws)" }
    set dev ""
    foreach d [get_device_names -hardware_name $hw] { if {[string match "*10M50*" $d]} { set dev $d; break } }
    if {$dev eq ""} {
        foreach d [get_device_names -hardware_name $hw] { if {[string match "@1*" $d]} { set dev $d; break } }
    }
    if {$dev eq ""} { fail "no device on the JTAG chain of $hw" }
    info_ "cable: $hw, device: $dev"
    open_device -hardware_name $hw -device_name $dev
    device_lock -timeout 10000
}
proc be_close {} { global opt; if {!$opt(dry)} { catch {device_unlock}; catch {close_device} } }
set nscan 0
proc be_ir {v} {
    global opt nscan
    if {$opt(dry)} { set emu::ir $v; return }
    device_virtual_ir_shift -instance_index $opt(inst) -ir_value $v -no_captured_ir_value
}
# returns hex string of captured data when capture=1
proc be_dr {nbits hex capture} {
    global opt nscan
    incr nscan
    if {$opt(dry)} { set r [emu::dr $nbits $hex]; return [expr {$capture ? $r : ""}] }
    if {$capture} {
        return [device_virtual_dr_shift -instance_index $opt(inst) -length $nbits -dr_value $hex -value_in_hex]
    }
    device_virtual_dr_shift -instance_index $opt(inst) -length $nbits -dr_value $hex -value_in_hex -no_captured_dr_value
    return ""
}

# ---------------------------------------------------------------------------------------------------------------------
# Loader protocol
# ---------------------------------------------------------------------------------------------------------------------
proc ld_setaddr {a} { global IR; be_ir $IR(SETADDR); be_dr 32 [format %08x [expr {$a}]] 0 }
proc ld_ctrl {v} { global IR; be_ir $IR(CTRL); be_dr 32 [format %08x $v] 0 }
proc ld_status {} {
    global IR
    be_ir $IR(STATUS)
    set w [hex2words [be_dr 160 [string repeat 0 40] 1] 5]
    return [dict create magic [lindex $w 0] flags [lindex $w 1] count [lindex $w 2] crc [lindex $w 3] addr [lindex $w 4]]
}
proc ld_status_wait_idle {} {
    for {set k 0} {$k < 2000} {incr k} {
        set s [ld_status]
        if {!([dict get $s flags] & 1)} { return $s }
        after 1
    }
    fail "loader stays busy (SDRAM or bus not responding?)"
}
proc ld_check_magic {s} {
    global MAGIC
    if {[dict get $s magic] != $MAGIC} {
        fail [format "STATUS magic 0x%08x, expected 0x%08x (loader not in the bitstream, wrong instance, or JTAG bit order)" [dict get $s magic] $MAGIC]
    }
}
# Words that arrived too late for an earlier READ stay in the read FIFO (64 deep) and would shift everything after them.
# Shift out more than the FIFO holds, then clear the underrun flag this causes.
proc ld_drain {} {
    global IR
    after 20
    be_ir $IR(READ)
    be_dr [expr {72*32}] [string repeat 0 [expr {72*8}]] 1
    ld_ctrl 2
}

proc ld_read_words {a n} {
    global IR
    set out {}
    ld_drain
    ld_setaddr $a
    while {$n > 0} {
        set c [expr {$n > 64 ? 64 : $n}]
        for {set try 0} {$try < 5} {incr try} {
            be_ir $IR(RDREQ); be_dr 32 [format %08x $c] 0
            after [expr {1 + 5*$try}]
            be_ir $IR(READ)
            set got [hex2words [be_dr [expr {$c*32}] [string repeat 0 [expr {$c*8}]] 1] $c]
            set s [ld_status]
            if {!([dict get $s flags] & 8)} { break }
            # read FIFO ran dry (RDREQ not finished yet): clear the flag, drain what is left, retry this chunk
            ld_drain
            ld_setaddr [expr {$a + 4*[llength $out]}]
        }
        if {$try >= 5} { fail "JTAG read underrun after 5 retries" }
        set out [concat $out $got]
        incr n -$c
    }
    return $out
}

proc ld_load {name data addr} {
    global IR opt nscan
    set pad [expr {(4 - [string length $data] % 4) % 4}]
    if {$pad} { append data [string repeat \0 $pad] }
    set nwords [expr {[string length $data] / 4}]
    set expect_crc [zlib crc32 $data]
    info_ [format "%s: %d bytes (%d words) -> 0x%08x" $name [expr {$nwords*4 - $pad}] $nwords $addr]
    ld_ctrl 3
    ld_setaddr $addr
    be_ir $IR(WRITE)
    set t0 [clock milliseconds]
    set chunk_bytes [expr {$opt(chunk) * 4}]
    set pos 0
    set total [string length $data]
    set next_report 0
    while {$pos < $total} {
        set c [string range $data $pos [expr {$pos + $chunk_bytes - 1}]]
        set nw [expr {[string length $c] / 4}]
        be_dr [expr {$nw*32}] [bytes2hex $c] 0
        incr pos [string length $c]
        if {$pos >= $next_report} {
            set dt [expr {([clock milliseconds] - $t0) / 1000.0}]
            if {$dt > 0} { set rate [format %.1f [expr {$pos / 1024.0 / $dt}]] } else { set rate "-" }
            puts -nonewline [format "\r  %3d%%  %d / %d KiB  %s KiB/s   " [expr {$pos*100/$total}] [expr {$pos/1024}] [expr {$total/1024}] $rate]
            flush stdout
            set next_report [expr {$pos + 262144}]
        }
    }
    puts ""
    set s [ld_status_wait_idle]
    ld_check_magic $s
    set dt [expr {([clock milliseconds] - $t0) / 1000.0}]
    set fl [dict get $s flags]
    if {$fl & 4} { fail "$name: command FIFO overflow (flag ovf): words were lost, lower TCK rate or --chunk-words, or check the bus" }
    if {$fl & 2} { fail "$name: Wishbone bus error during the transfer" }
    if {[dict get $s count] != $nwords} { fail [format "$name: word count %d, expected %d" [dict get $s count] $nwords] }
    if {[dict get $s crc] != $expect_crc} {
        fail [format "$name: CRC32 mismatch: device 0x%08x, host 0x%08x" [dict get $s crc] $expect_crc]
    }
    info_ [format "%s: CRC32 0x%08x OK, %d words, %.1f s, %d DR scans so far" $name $expect_crc $nwords $dt $nscan]
}

proc ld_wait_ready {} {
    global opt
    info_ "waiting for BOOT_READY in scratch CSR $opt(scratch) (BIOS finished SDRAM init)..."
    set t0 [clock seconds]
    while 1 {
        set v [lindex [ld_read_words [expr {$opt(scratch)}] 1] 0]
        if {$v == [expr {$opt(ready)}]} { info_ "BOOT_READY seen"; return }
        if {[clock seconds] - $t0 > $opt(ready_timeout)} {
            fail [format "timeout: scratch = 0x%08x, expected BOOT_READY 0x%08x (BIOS boot method missing? use --no-handshake to skip)" $v [expr {$opt(ready)}]]
        }
        after 200
    }
}

# ---------------------------------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------------------------------
if {$opt(selftest)} {
    expr {srand(7)}
    set loads {}
    foreach {nm size addr} {selftest_fw 100003 0x40000000 selftest_wad 40000 0x43000000} {
        set bl {}
        for {set k 0} {$k < $size} {incr k} { lappend bl [expr {int(rand()*256)}] }
        set d [binary format c* $bl]
        lappend loads [list "@mem:$nm" $addr $d]
    }
}

be_open
set s [ld_status]
ld_check_magic $s
info_ [format "loader STATUS: flags=0x%08x words=%d crc=0x%08x addr=0x%08x" [dict get $s flags] [dict get $s count] [dict get $s crc] [dict get $s addr]]
if {$opt(status)} { be_close; exit 0 }

if {[llength $loads]} {
    if {$opt(handshake)} { ld_wait_ready }
    foreach l $loads {
        if {[string match "@mem:*" [lindex $l 0]]} {
            ld_load [string range [lindex $l 0] 5 end] [lindex $l 2] [expr {[lindex $l 1]}]
        } else {
            set f [lindex $l 0]
            if {![file exists $f]} { be_close; fail "file not found: $f" }
            set fh [open $f rb]; set data [read $fh]; close $fh
            ld_load [file tail $f] $data [expr {[lindex $l 1]}]
        }
    }
}
foreach dmp $dumps {
    set a [expr {[lindex $dmp 0]}]; set n [lindex $dmp 1]
    set w [ld_read_words $a $n]
    set k 0
    foreach x $w { puts [format "0x%08x: 0x%08x" [expr {$a + 4*$k}] $x]; incr k }
}
if {$opt(go)} {
    ld_ctrl 1
    ld_setaddr [expr {$opt(scratch)}]
    be_ir $IR(WRITE); be_dr 32 [format %08x [expr {$opt(goval)}]] 0
    set s [ld_status_wait_idle]
    if {[dict get $s flags] & 6} { be_close; fail "GO word write failed" }
    info_ [format "BOOT_GO 0x%08x written to scratch CSR" [expr {$opt(goval)}]]
}
if {$opt(dry)} {
    if {$opt(go) && !$emu::go_seen} { fail "dry-run: GO word never reached the scratch CSR" }
    if {$opt(selftest)} {
        set ok 1
        foreach l $loads {
            set data [lindex $l 2]; set a [expr {[lindex $l 1]}]
            set pad [expr {(4 - [string length $data] % 4) % 4}]; append data [string repeat \0 $pad]
            binary scan $data iu* ws
            set k 0
            foreach w $ws { if {![info exists emu::mem([expr {($a>>2)+$k}])] || $emu::mem([expr {($a>>2)+$k}]) != $w} { set ok 0; break }; incr k }
        }
        if {!$ok} { fail "dry-run: emulated memory differs from the images" }
        info_ "dry-run: emulated memory equals both images"
    }
    info_ "DRY RUN OK ($nscan DR scans)"
}
be_close
exit 0
