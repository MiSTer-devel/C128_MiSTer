derive_pll_clocks
derive_clock_uncertainty

# The VDC and reconfigurable video PLLs have no stable phase relationship to
# each other or to the system/framework clocks. Keep the main core PLL outputs
# related, but cut transfers to and from these independent video domains.
set core_video_clocks [get_clocks {emu|video_switch|pll_video|pll_video_inst|altera_pll_i|*|divclk}]
set vdc_video_clocks  [get_clocks {emu|pll_vdc|pll_vdc_inst|altera_pll_i|*|divclk}]

set video_clocks_available [expr {
   [get_collection_size $core_video_clocks] != 0 &&
   [get_collection_size $vdc_video_clocks] != 0
}]

if {$video_clocks_available} {
   set_clock_groups -asynchronous \
      -group $core_video_clocks \
      -group $vdc_video_clocks \
      -group [get_clocks {emu|pll|pll_inst|altera_pll_i|*|divclk}] \
      -group [get_clocks {pll_hdmi|pll_hdmi_inst|altera_pll_i|*[0].*|divclk}] \
      -group [get_clocks {pll_audio|pll_audio_inst|altera_pll_i|*[0].*|divclk}] \
      -group [get_clocks {spi_sck}] \
      -group [get_clocks {hdmi_sck}] \
      -group [get_clocks {*|h2f_user0_clk}] \
      -group [get_clocks {FPGA_CLK1_50}] \
      -group [get_clocks {FPGA_CLK2_50}] \
      -group [get_clocks {FPGA_CLK3_50}]
} elseif {[info exists ::quartus(nameofexecutable)] &&
          $::quartus(nameofexecutable) eq "quartus_sta"} {
   error "The reconfigurable core video or VDC video clock was not found"
}

# Net delay constraints still apply between asynchronous clock groups.
# Bound the direct crossings for the bundled request and fixed response sample.
# Quartus can replicate registers during fitting. Check each logical bit
# separately so a replica cannot mask a missing bit, then constrain all copies.
set vdc_missing {}
foreach {group controls bus} {
   vdc_req_src {vdcReq}                         {}
   vdc_req_dst {vdcReqMeta}                     {}
   vdc_cmd_src {vdcSelect vdcWe vdcRs}          vdcWriteData
   vdc_cmd_dst {vdcBusSelect vdcBusWe vdcBusRs} vdcBusData
   vdc_rsp_src {}                               vdc|db_out
   vdc_rsp_dst {}                               vdcData
} {
   set names {}
   foreach control $controls {
      lappend names emu|fpga64|$control
   }
   if {$bus ne ""} {
      for {set bit 0} {$bit < 8} {incr bit} {
         lappend names [format {emu|fpga64|%s[%d]} $bus $bit]
      }
   }
   foreach name $names {
      if {[get_collection_size [get_registers -nowarn $name]] == 0} {
         lappend vdc_missing $name
      }
   }
   set $group [get_registers -nowarn $names]
}

if {[llength $vdc_missing] == 0} {
   set_net_delay -max 4.0 -from $vdc_req_src -to $vdc_req_dst
   set_net_delay -max 8.0 -from $vdc_cmd_src -to $vdc_cmd_dst
   set_net_delay -max 4.0 -from $vdc_rsp_src -to $vdc_rsp_dst
} elseif {[info exists ::quartus(nameofexecutable)] &&
          $::quartus(nameofexecutable) eq "quartus_sta"} {
   error "Missing VDC bus crossing registers: [join $vdc_missing {, }]"
}
