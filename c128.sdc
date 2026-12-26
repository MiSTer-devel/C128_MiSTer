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
set vdc_req_src [get_registers -nowarn {emu|fpga64|vdcReq}]
set vdc_req_dst [get_registers -nowarn {emu|fpga64|vdcReqMeta}]
set vdc_cmd_src [get_registers -nowarn {emu|fpga64|vdcSelect emu|fpga64|vdcWe emu|fpga64|vdcRs emu|fpga64|vdcWriteData[*]}]
set vdc_cmd_dst [get_registers -nowarn {emu|fpga64|vdcBusSelect emu|fpga64|vdcBusWe emu|fpga64|vdcBusRs emu|fpga64|vdcBusData[*]}]
set vdc_rsp_src [get_registers -nowarn {emu|fpga64|vdc|db_out[*]}]
set vdc_rsp_dst [get_registers -nowarn {emu|fpga64|vdcData[*]}]
if {[get_collection_size $vdc_req_src] == 1 && [get_collection_size $vdc_req_dst] == 1 &&
    [get_collection_size $vdc_cmd_src] == 11 && [get_collection_size $vdc_cmd_dst] == 11 &&
    [get_collection_size $vdc_rsp_src] == 8 && [get_collection_size $vdc_rsp_dst] == 8} {
   set_net_delay -max 4.0 -from $vdc_req_src -to $vdc_req_dst
   set_net_delay -max 8.0 -from $vdc_cmd_src -to $vdc_cmd_dst
   set_net_delay -max 4.0 -from $vdc_rsp_src -to $vdc_rsp_dst
} elseif {[info exists ::quartus(nameofexecutable)] &&
          $::quartus(nameofexecutable) eq "quartus_sta"} {
   error "The VDC bus crossing registers were not found"
}
