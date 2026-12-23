//-------------------------------------------------------------------------------
//
// Reworked and adapted to MiSTer by Sorgelig@MiSTer (07.09.2018)
//
// Commodore 1541/157x to SD card by Dar (darfpga@aol.fr)
// http://darfpga.blogspot.fr
//
// c1541_logic    from : Mark McDougall
// via6522        from : Gideon Zweijtzer  <gideon.zweijtzer@gmail.com>
// c1541_track    from : Sorgelig@MiSTer
//
// c1541_logic    modified for : slow down CPU (EOI ack missed by real c64)
//                             : remove iec internal OR wired
//                             : synched atn_in (sometime no IRQ with real c64)
//
// Input clk 16MHz
//
// Extended with support for 157x models by Erik Scheffers
//
//-------------------------------------------------------------------------------

module c157x_drv #(parameter DRIVE, parameter SWAP_CLKS=22'h3fffff)
(
	//clk ports
	input         clk,
	input         reset,

	input   [1:0] drv_mode,

	input         ce,
	input         wd_ce,
	input   [1:0] ph2_r,
	input   [1:0] ph2_f,

	input         img_mounted,
	input         img_readonly,
	input  [31:0] img_size,
	input   [3:0] img_type,
	input   [2:0] rpm,
	input         wobble,
	output    reg disk_ready,
	output  [7:0] out_track,
	output        out_we,
	
	input         img_ds,
	input         img_gcr,
	input         img_mfm,

	output        led,

	input         iec_atn_i,
	input         iec_data_i,
	input         iec_clk_i,
	input         iec_fclk_i,
	output        iec_data_o,
	output        iec_clk_o,
	output        iec_fclk_o,

	// parallel bus
	input   [7:0] par_data_i,
	input         par_stb_i,
	output  [7:0] par_data_o,
	output        par_stb_o,

	input         ext_en,
	input         extram_en,
	output [14:0] rom_addr,
	input   [7:0] rom_data,

	//clk_sys ports
	input         clk_sys,

	output [31:0] sd_lba,
	output  [5:0] sd_blk_cnt,
	output        sd_rd,
	output        sd_wr,
	input         sd_ack,
	input  [15:0] sd_buff_addr,
	input   [7:0] sd_buff_dout,
	output  [7:0] sd_buff_din,
	input         sd_buff_wr,

	output        ddr_req,
	output [28:0] ddr_addr,
	output  [5:0] ddr_words,
	output        ddr_write,
	output        ddr_pack_we,
	output  [4:0] ddr_pack_addr,
	output [63:0] ddr_pack_data,
	input         ddr_ready,
	input         ddr_valid,
	input  [63:0] ddr_data
);

localparam SD_BLK_CNT_1541 = 31;
localparam SD_BLK_CNT_157X = 52;

wire [5:0] track_blocks = |drv_mode ? 6'(SD_BLK_CNT_157X) : 6'(SD_BLK_CNT_1541);
wire flushing;
assign led = act | sd_busy | flushing;

typedef enum bit [1:0] {MOUNT_IDLE, MOUNT_REMOVE, MOUNT_EMPTY, MOUNT_INSERT} mount_state_t;
mount_state_t mount_state = MOUNT_IDLE;
reg readonly = 0, present = 0, old_mounted = 0;
reg [21:0] phase_timer = 0;
wire disk_present = present && mount_state == MOUNT_IDLE;
wire wps_n = mount_state == MOUNT_IDLE ? !disk_present || !readonly :
             mount_state == MOUNT_EMPTY;

always @(posedge clk) begin
	old_mounted <= img_mounted;
	disk_ready <= mount_state == MOUNT_IDLE;
	if (~old_mounted & img_mounted) begin
		readonly <= img_readonly;
		present <= img_type[1] && |img_size;
		phase_timer <= SWAP_CLKS;
		mount_state <= present ? MOUNT_REMOVE : MOUNT_EMPTY;
	end else if (ce && mount_state != MOUNT_IDLE) begin
		if (phase_timer != 0) phase_timer <= phase_timer - 1'd1;
		else begin
			phase_timer <= SWAP_CLKS;
			case (mount_state)
				MOUNT_REMOVE: mount_state <= present ? MOUNT_EMPTY : MOUNT_IDLE;
				MOUNT_EMPTY:  mount_state <= present ? MOUNT_INSERT : MOUNT_IDLE;
				default:      mount_state <= MOUNT_IDLE;
			endcase
		end
	end
end

// reset drive when drive mode changes
reg reset_drv;
always @(posedge clk) begin
	reg [1:0] last_drv_mode;
	reg [3:0] reset_hold;

	if (reset) begin
		last_drv_mode <= drv_mode;
		reset_hold    <= 0;
		reset_drv	  <= 1;
	end
	else if (ph2_r[0]) begin
		last_drv_mode <= drv_mode;
		if (last_drv_mode != drv_mode) begin
			reset_hold <= '1;
			reset_drv  <= 1;
		end
		else if (reset_hold)
			reset_hold <= reset_hold - 1'd1;
		else
			reset_drv  <= 0;
	end
end

wire       mode, wgate;
wire [1:0] stp;
wire       mtr;
wire       act;
wire       fdc_busy;
wire [1:0] freq;

c157x_logic #(.DRIVE(DRIVE)) c157x_logic
(
	.clk(clk),
	.reset(reset_drv),
	.drv_mode(drv_mode),

	.wd_ce(wd_ce),
	.ph2_r(ph2_r),
	.ph2_f(ph2_f),

	// serial bus
	.iec_clk_in(iec_clk_i),
	.iec_data_in(iec_data_i),
	.iec_atn_in(iec_atn_i),
	.iec_fclk_in(iec_fclk_i),
	.iec_clk_out(iec_clk_o),
	.iec_data_out(iec_data_o),
	.iec_fclk_out(iec_fclk_o),

	.ext_en(ext_en),
	.extram_en(extram_en),
	.rom_addr(rom_addr),
	.rom_data(rom_data),

	// parallel bus
	.par_data_in(par_data_i),
	.par_stb_in(par_stb_i),
	.par_data_out(par_data_o),
	.par_stb_out(par_stb_o),

	// drive signals
	.wps_n(wps_n),
	.act(act),
	.side(side),
	.mode(mode),
	.wgate(wgate),
	.fdc_busy(fdc_busy),

	// .din(dgcr_do),
	// .dout(gcr_di),
	// .mode(mode),
	.stp(stp),
	.mtr(mtr),
	.freq(freq),
	// .soe(soe),
	// .ted(ted),
	// .sync_n(dgcr_sync_n),
	// .byte_n(dgcr_byte_n),

	.hinit(hinit),
	.hclk(hclk),
	.hf(hf),
	.gcr_track(gcr_track),
	.ht(ht),
	.tr00_sense(~|track),
	.index_sense(index),
	.drive_enable(drive_enable),
	.disk_present(disk_present),

	.img_mfm(img_mfm)
);

// wire  [7:0] gcr_di;
// assign      sd_buff_din = /*gcr_mode ? dgcr_sd_buff_dout : gcr_sd_buff_dout*/ dgcr_sd_buff_dout;

wire track_busy, save_ack, save_ack_s;
wire save_pending = save_track != save_ack_s;
wire sd_busy = track_busy | save_pending;
iecdrv_sync busy_sync(clk, busy, track_busy);
iecdrv_sync save_ack_sync(clk, save_ack, save_ack_s);

// wire [7:0]  gcr_do, gcr_sd_buff_dout;
// wire        gcr_sync_n, gcr_byte_n, gcr_we;

// c1541_gcr c1541_gcr
// (
// 	.clk(clk),
// 	.ce(ce & ~gcr_mode),

// 	.dout(gcr_do),
// 	.din(gcr_di),
// 	.mode(mode),
// 	.mtr(mtr),
// 	.freq(freq),
// 	.sync_n(gcr_sync_n),
// 	.byte_n(gcr_byte_n),

// 	.track(track[6:1]+1'd1),
// 	.busy(sd_busy | ~disk_present),
// 	.we(gcr_we),

// 	.sd_clk(clk_sys),
// 	.sd_lba(sd_lba),
// 	.sd_buff_addr(sd_buff_addr[12:0]),
// 	.sd_buff_dout(sd_buff_dout),
// 	.sd_buff_din(gcr_sd_buff_dout),
// 	.sd_buff_wr(sd_ack & sd_buff_wr & ~gcr_mode)
// );

// wire [7:0] dgcr_do, dgcr_sd_buff_dout;
// wire       dgcr_sync_n, dgcr_byte_n, dgcr_we, dgcr_index_n;

// c1541_direct_gcr c1541_direct_gcr
// (
// 	.clk(clk),
// 	.ce(ce /*& gcr_mode*/),
// 	.reset(reset_drv),

// 	// .dout(dgcr_do),
// 	// .din(gcr_di),
// 	.mode(mode),
// 	.mtr(mtr),
// 	.freq(freq),
// 	// .soe(soe),
// 	// .ted(ted),
// 	// .sync_n(dgcr_sync_n),
// 	// .byte_n(dgcr_byte_n),
// 	// .index_n(dgcr_index_n),

// 	.busy(sd_busy | ~disk_present),
// 	.we(dgcr_we),

// 	.sd_clk(clk_sys),
// 	.sd_buff_addr(sd_buff_addr),
// 	.sd_buff_dout(sd_buff_dout),
// 	.sd_buff_din(dgcr_sd_buff_dout),
// 	.sd_buff_wr(sd_ack & sd_buff_wr /*& gcr_mode*/)
// );

wire hinit, hclk, hf, ht, index, gcr_track, write, sd_update;
wire drive_enable = disk_present & mtr;
wire dma_wr, sd_load;
wire [13:0] dma_addr, dma_len;
wire [63:0] dma_data, dma_q;
wire [1:0] dma_freq;

c157x_heads #(.DRIVE(DRIVE), .TRACK_BUF_LEN(SD_BLK_CNT_157X*256)) c157x_heads
(
	.clk(clk),
	.ce(ce),
	.reset(reset_drv),
	.enable(drive_enable),
	.writable(!readonly),
	.img_ds(img_ds),
	.img_gcr(img_gcr),
	.img_mfm(img_mfm),
	.rpm(rpm),
	.wobble(wobble),

	.freq(freq),
	.side(side),
	.mode(mode),
	.wgate(wgate),
	.write(write),

	.hinit(hinit),
	.hclk(hclk),
	.hf(hf),
	.ht(ht),

	.index(index),
	.gcr_track(gcr_track),

	.sd_busy(sd_busy),
	.sd_clk(clk_sys),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_wr(sd_load & sd_ack & sd_buff_wr),
	.sd_update(sd_update),

	.dma_wr(dma_wr),
	.dma_addr(dma_addr),
	.dma_data(dma_data),
	.dma_q(dma_q),
	.dma_len(dma_len),
	.dma_freq(dma_freq)
);

wire busy;

c157x_track #(.DRIVE(DRIVE), .TRACK_BUF_LEN(SD_BLK_CNT_157X*256)) c157x_track
(
	.clk(clk_sys),
	.reset(reset_drv),

	.sd_lba(sd_lba),
	.sd_blk_cnt(sd_blk_cnt),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_load(sd_load),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_din(sd_buff_din),

	.freq(freq),

	.save_track(save_track),
	.save_ack(save_ack),
	.change(img_mounted && !old_mounted),
	.img_size(img_size),
	.raw_image(img_type[2]),
	.gcr_image(img_type[1]),
	.track_blocks(track_blocks),
	.track(track),
	.busy(busy),
	.flushing(flushing),

	.ddr_req(ddr_req),
	.ddr_addr(ddr_addr),
	.ddr_words(ddr_words),
	.ddr_write(ddr_write),
	.ddr_pack_we(ddr_pack_we),
	.ddr_pack_addr(ddr_pack_addr),
	.ddr_pack_data(ddr_pack_data),
	.ddr_ready(ddr_ready),
	.ddr_valid(ddr_valid),
	.ddr_data(ddr_data),

	.dma_wr(dma_wr),
	.dma_addr(dma_addr),
	.dma_data(dma_data),
	.dma_q(dma_q),
	.dma_len(dma_len),
	.dma_freq(dma_freq)
);

wire      side;
reg [7:0] track;
reg       save_track = 0;
reg       track_modified = 0;
reg [6:0] track_num = 36;
reg [1:0] move = 0, stp_old = 0;
reg       side_old = 0;

always @(posedge clk) begin
	track <= track_num + (side ? 8'd84 : 8'd0);

	side_old <= side;
	stp_old <= stp;
	move <= stp - stp_old;

	if (sd_update && !save_pending) track_modified <= 1;
	if (img_mounted) track_modified <= 0;

	if (reset_drv) begin
		track_num <= 36;
		side_old <= 0;
		track_modified <= 0;
	end else begin
		if (mtr) begin
			if (move[0] && !move[1] && track_num < 83) track_num <= track_num + 1'b1;
			if (move[0] &&  move[1] && track_num > 0 ) track_num <= track_num - 1'b1;
			if ((move[0] || side != side_old) && (track_modified || sd_update) && !save_pending) begin
				save_track <= ~save_track;
				track_modified <= 0;
			end
		end

		if (track_modified && !write && !act && !fdc_busy && !sd_busy) begin	// stopping activity
			save_track <= ~save_track;
			track_modified <= 0;
		end
	end
end

assign out_track = track;
assign out_we = track_modified | flushing;

endmodule
