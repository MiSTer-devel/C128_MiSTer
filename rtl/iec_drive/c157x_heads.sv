//-------------------------------------------------------------------------------
//
// C1541/157x sd-card to read/write head signals conversion
//
// Base on C1541 direct gcr module (C) 2021 Alexey Melnikov
//
// Changes for 157x by Erik Scheffers
//
//-------------------------------------------------------------------------------

module c157x_heads #(parameter DRIVE=0, TRACK_BUF_LEN=52*256)
(
	input        clk,
	input        ce,
	input        reset,
	input        enable,
	input        writable,

	input        img_ds,
	input        img_gcr,
	input        img_mfm,
	input  [2:0] rpm,
	input        wobble,

	input  [1:0] freq,
	input        side,
	input        mode,
	input        wgate,
	output       write,

	input        hinit,
	output reg   hclk = 0,
	output reg   hf = 0,
	input        ht,

	output reg   index = 0,
	output       gcr_track,

	input        sd_busy,
	input        sd_clk,
	input [15:0] sd_buff_addr,
	input  [7:0] sd_buff_dout,
	input        sd_buff_wr,
	output       sd_update,

	input        dma_wr,
	input [13:0] dma_addr,
	input [63:0] dma_data,
	output [63:0] dma_q,
	output [13:0] dma_len,
	output [1:0] dma_freq
);

wire write_ok = enable && writable && (!side || img_ds);
assign write = write_ok && ((img_gcr && !mode) ^ (img_mfm && wgate));
assign sd_update = buff_we;

// Do not route a raw MFM track through the GCR decoder or change its 500 kHz
// bitcell timing. During write gate assertion the WD1770 can create MFM.
wire mfm = track_len[13] || (img_mfm && wgate);
assign gcr_track = !mfm;
wire [5:0] bitrate = mfm ? 6'd32 : {2'b00, freq, 2'b00};
wire [13:0] nominal_len = freq == 0 ? 14'd6250 :
                          freq == 1 ? 14'd6666 :
                          freq == 2 ? 14'd7142 : 14'd7692;

reg [13:0] track_len = 0;
reg [7:0] sd_len_low;
reg [1:0] write_freq;
assign dma_len = track_len;
assign dma_freq = write_freq;

always @(posedge sd_clk) begin
	if (sd_buff_wr && sd_buff_addr == 0) sd_len_low <= sd_buff_dout;

	if ((dma_wr && dma_addr == 0) || (sd_buff_wr && sd_buff_addr == 1)) begin
		if (dma_wr)
			track_len <= dma_data[15:0] <= 16'(TRACK_BUF_LEN-2) ?
			             dma_data[13:0] : 14'(TRACK_BUF_LEN-2);
		else
			track_len <= {sd_buff_dout, sd_len_low} <= 16'(TRACK_BUF_LEN-2) ?
			             {sd_buff_dout[5:0], sd_len_low} : 14'(TRACK_BUF_LEN-2);
	end else if (!sd_busy && (write || buff_init)) begin
		write_freq <= freq;
		if (track_len == 0 || wgate != track_len[13] || write_freq != freq)
			track_len <= wgate ? 14'd12500 : nominal_len;
	end
end

reg [13:0] buff_addr = 2;
reg [7:0] buff_di;
reg buff_we = 0;
wire [7:0] buff_do;
wire [63:0] head_words;
reg [2:0] head_lane, head_lane_d;
always @(posedge clk) begin
	head_lane <= buff_addr[2:0];
	head_lane_d <= head_lane;
end
assign buff_do = head_words[head_lane_d*8 +: 8];

generate
genvar lane;
for (lane = 0; lane < 8; lane = lane + 1) begin : buffer_bank
	iecdrv_trackmem #(11, (TRACK_BUF_LEN+7)/8) buffer
	(
		.clock_a(sd_clk),
		.address_a(!dma_wr && sd_buff_wr ? sd_buff_addr[13:3] : dma_addr[13:3]),
		.data_a(dma_wr ? dma_data[lane*8 +: 8] : sd_buff_dout),
		.wren_a(dma_wr || (sd_buff_wr && sd_buff_addr < 16'(TRACK_BUF_LEN) &&
		                   sd_buff_addr[2:0] == 3'(lane))),
		.q_a(dma_q[lane*8 +: 8]),

		.clock_b(clk),
		.address_b(buff_addr[13:3]),
		.data_b(buff_di),
		.wren_b(buff_we && buff_addr[2:0] == 3'(lane)),
		.q_b(head_words[lane*8 +: 8])
	);
end
endgenerate

// The spindle advances an angular coordinate independent of the GCR decoder's
// bit clock. Multiplying by the loaded track length preserves the angle across
// seeks and gives each track one revolution even when bit densities differ.
reg [41:0] angle = 0;
reg [35:0] cell_product = 0;
reg [16:0] last_cell = 0;
wire [16:0] cell_pos = cell_product[35:19];
wire [13:0] geometry_len = track_len == 0 || mfm ? nominal_len : track_len;
wire new_cell = cell_pos != last_cell;
reg [20:0] rpm_step;
// 42-bit turns per 16 MHz enable, rounded to the closest step.
always_comb case (rpm)
	1: rpm_step = 21'd1374848; // 300.1 RPM
	2: rpm_step = 21'd1376680; // 300.5 RPM
	3: rpm_step = 21'd1378971; // 301 RPM
	4: rpm_step = 21'd1383552; // 302 RPM
	5: rpm_step = 21'd1369808; // 299 RPM
	6: rpm_step = 21'd1372099; // 299.5 RPM
	7: rpm_step = 21'd1373931; // 299.9 RPM
	default: rpm_step = 21'd1374390; // 300 RPM
endcase

// 4.5 wobble cycles per minute, with a triangular variation of +/- 0.24 RPM.
reg [15:0] wobble_timer = 0;
reg signed [11:0] wobble_step = 0;
reg wobble_up = 1;
wire signed [21:0] wobble_delta = wobble ? {{10{wobble_step[11]}}, wobble_step} : 22'sd0;
wire signed [21:0] angular_step = $signed({1'b0, rpm_step}) + wobble_delta;
wire [42:0] next_angle = {1'b0, angle} + {21'b0, angular_step};

always @(posedge clk) begin
	cell_product <= angle[41:20] * geometry_len;
	last_cell <= cell_pos;
	if (reset || !enable || (hinit && !mfm)) angle <= 0;
	else if (ce) angle <= next_angle[41:0];

	if (reset) begin
		wobble_timer <= 0;
		wobble_step <= 0;
		wobble_up <= 1;
	end else if (ce && enable && wobble) begin
		wobble_timer <= wobble_timer + 1'd1;
		if (wobble_timer == 16'd48484) begin
			wobble_timer <= 0;
			wobble_step <= wobble_up ? wobble_step + 12'sd1 : wobble_step - 12'sd1;
			if (wobble_step == 12'sd1099) wobble_up <= 0;
			if (wobble_step == -12'sd1099) wobble_up <= 1;
		end
	end
end

reg [31:0] noise = 32'h1234abcd ^ (32'h1020304 * DRIVE);
wire [31:0] noise_a = noise ^ (noise << 13);
wire [31:0] noise_b = noise_a ^ (noise_a >> 17);
reg [8:0] reload_flux = 9'd288, reload_noise = 9'd32;
reg [9:0] flux_timer = 10'd256;
reg [3:0] decode_div = 0, decode_phase = 0;
reg flux_pending = 0;
wire gcr_read = enable && !mfm && !write && !sd_busy;
wire raw_flux = gcr_read && track_len != 0 && new_cell && buff_do[~last_cell[2:0]];

always @(posedge clk) begin
	noise <= noise_b ^ (noise_b << 5);
	if (noise[20:16] < 5'd31) reload_flux <= 9'd288 + {4'd0, noise[20:16]};
	if (noise[24:16] < 9'd367) reload_noise <= 9'd32 + noise[24:16];

	if (raw_flux) flux_pending <= 1;
	if (reset || !gcr_read) begin
		flux_pending <= 0;
		flux_timer <= 10'd256;
		decode_div <= {2'b0, freq};
		decode_phase <= 0;
	end else if (ce) begin
		flux_pending <= 0;
		case ({raw_flux || flux_pending, !flux_timer})
			2'b00: flux_timer <= flux_timer - 1'd1;
			2'b01: flux_timer <= {1'b0, reload_noise};
			default: flux_timer <= {1'b0, reload_flux};
		endcase

		if (raw_flux || flux_pending || !flux_timer) begin
			decode_div <= {2'b0, freq};
			decode_phase <= 0;
		end else if (&decode_div) begin
			decode_div <= {2'b0, freq};
			decode_phase <= decode_phase + 1'd1;
		end else decode_div <= decode_div + 1'd1;
	end
end

reg buff_init = 0;
reg [5:0] bit_clk_cnt = 0;
reg [2:0] bit_cnt = 0;
reg write_old = 0, mfm_old = 0, busy_old = 0;
reg [21:0] empty_index = 22'd3200000;

always @(posedge clk) begin
	index <= 0;
	hclk <= 0;
	buff_we <= 0;
	write_old <= write;
	busy_old <= sd_busy;
	mfm_old <= mfm;

	if (reset || !enable) begin
		buff_init <= 0;
		buff_addr <= 2;
		bit_clk_cnt <= bitrate;
		bit_cnt <= 0;
		empty_index <= 22'd3200000;
		hf <= 0;
	end else if (sd_busy) begin
		buff_init <= 0;
		bit_clk_cnt <= bitrate;
		bit_cnt <= 0;
	end else if (hinit && write) begin
		buff_di <= 8'h55;
		buff_init <= 1;
		buff_addr <= 1;
		bit_clk_cnt <= bitrate;
		bit_cnt <= 0;
	end else if (buff_init) begin
		if (buff_addr >= track_len + 14'd1) begin
			buff_addr <= 2;
			buff_init <= 0;
		end else begin
			buff_addr <= buff_addr + 1'd1;
			buff_we <= 1;
		end
	end else if (!mfm && !write) begin
		buff_addr <= 14'(cell_pos[16:3]) + 14'd2;
		if (ce) begin
			index <= next_angle[42];
			if (!(raw_flux || flux_pending || !flux_timer) &&
			    (&decode_div) && decode_phase[1:0] == 2'b01) begin
				hf <= !decode_phase[3:2];
				hclk <= 1;
			end
		end
	end else if (busy_old || mfm != mfm_old || (write && !write_old)) begin
		// A sector write starts at the current head position. Rewind only
		// on a new MFM track or when the previous address is out of range.
		if ((mfm && (busy_old || !mfm_old)) || buff_addr >= track_len + 14'd2)
			buff_addr <= 2;
		bit_clk_cnt <= bitrate;
		bit_cnt <= 0;
	end else if (ce) begin
		bit_clk_cnt <= bit_clk_cnt + 1'd1;
		if (empty_index != 0) empty_index <= empty_index - 1'd1;
		if ((!mfm && next_angle[42]) ||
		    (mfm && ((track_len != 0 && buff_addr == 2 && bit_cnt == 0 && bit_clk_cnt == 48) ||
		             (track_len == 0 && empty_index == 0)))) begin
			index <= 1;
			empty_index <= 22'd3200000;
		end

		if (bit_clk_cnt == 48 && (track_len != 0 || !write)) begin
			if (write) begin
				buff_di[~bit_cnt] <= ht;
				hf <= ht;
				if (&bit_cnt) buff_we <= 1;
			end else begin
				hf <= track_len != 0 && buff_do[~bit_cnt];
				hclk <= 1;
			end
		end

		if (&bit_clk_cnt) begin
			bit_clk_cnt <= bitrate;
			bit_cnt <= bit_cnt + 1'd1;
			if (write) hclk <= 1;
			if (&bit_cnt)
				buff_addr <= buff_addr >= track_len + 14'd1 ? 14'd2 : buff_addr + 1'd1;
		end
	end
end

endmodule
