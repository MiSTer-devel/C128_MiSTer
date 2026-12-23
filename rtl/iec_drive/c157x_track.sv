// 
// c1541_track
// Copyright (c) 2016 Sorgelig
//
// This source file is free software: you can redistribute it and/or modify
// it under the terms of the Lesser GNU General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This source file is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <http://www.gnu.org/licenses/>.
//
//
/////////////////////////////////////////////////////////////////////////

// Extended with support for 157x models by Erik Scheffers

module c157x_track #(parameter DRIVE=0, TRACK_BUF_LEN=52*256)
(
	input clk,
	input reset,

	input change,
	input [31:0] img_size,
	input raw_image,
	input gcr_image,
	input [5:0] track_blocks,
	input [1:0] freq,
	input save_track,
	output save_ack,
	input [7:0] track,
	output busy,
	output flushing,

	output [31:0] sd_lba,
	output [5:0] sd_blk_cnt,
	output sd_rd,
	output sd_wr,
	output sd_load,
	input sd_ack,
	input [15:0] sd_buff_addr,
	output [7:0] sd_buff_din,

	output ddr_req,
	output reg [28:0] ddr_addr,
	output reg [5:0] ddr_words,
	output ddr_write,
	output ddr_pack_we,
	output [4:0] ddr_pack_addr,
	output [63:0] ddr_pack_data,
	input ddr_ready,
	input ddr_valid,
	input [63:0] ddr_data,

	output dma_wr,
	output [13:0] dma_addr,
	output [63:0] dma_data,
	input [63:0] dma_q,
	input [13:0] dma_len,
	input [1:0] dma_freq
);

// Main stages each G64/G71 or synthesized D64/D71 in its own 2 MiB.
localparam [28:0] IMAGE_BASE = DRIVE == 1 ? 29'h06040000 : 29'h06000000;
localparam [31:0] IMAGE_SPACE = 32'h00200000;
// Private 16 KiB slots, one per half-track (including the second side).
// Drive 8 uses 0x30800000-0x30a9ffff and drive 9 uses 0x30c00000-0x30e9ffff.
// The staging banks end at 0x30400000 and the compositor ends at 0x30480000.
localparam [28:0] SHADOW_BASE = 29'h06100000 + (29'(DRIVE) << 19);

typedef enum bit [4:0] {
	IDLE, SD_READ, SD_READ_REQ, SD_READ_ACK,
	HEADER_REQ, HEADER_DATA, OFFSET_REQ, OFFSET_DATA,
	PREFIX_REQ, PREFIX_DATA, TRACK_REQ, TRACK_DATA, TRACK_TAIL, EMPTY_TRACK,
	SAVE_START, SAVE_FETCH, SAVE_PIPE, SAVE_PACK, SAVE_REQ, SAVE_WAIT
} state_t;
state_t state = IDLE;

typedef enum bit [1:0] {IMAGE_READ, SHADOW_READ, SD_FILL} transfer_t;
transfer_t transfer = IMAGE_READ;
typedef enum bit [1:0] {SD_IDLE, SD_WRITE_REQ, SD_WRITE_ACK} sd_state_t;
sd_state_t sd_state = SD_IDLE;

wire [7:0] track_s;
wire [1:0] freq_s;
wire reset_s, save_s;
iecdrv_sync #(8) sync_track (clk, track, track_s);
iecdrv_sync #(2) sync_freq (clk, freq, freq_s);
iecdrv_sync sync_save (clk, save_track, save_s);
iecdrv_sync sync_reset (clk, reset, reset_s);

reg present = 0, allow_dma = 0;
reg [31:0] image_limit;
reg [167:0] shadow_valid = 0, dirty = 0;
reg [7:0] shadow_sd[168];
reg [7:0] scan_track = 0;
reg [7:0] loaded_track = '1;
reg [7:0] request_track;
reg [1:0] request_freq;
reg [5:0] request_blocks;
reg update = 1, save_seen = 0;
reg [31:0] write_lba;
reg [5:0] write_blocks;

reg [63:0] sd_buffer[(TRACK_BUF_LEN+7)/8];
reg [63:0] sd_word;
reg [15:0] sd_addr_d, sd_addr_q;
reg [13:0] sd_bytes, capture_len;

wire obsolete = update || change || reset_s;
wire seeking = present && (loaded_track != track_s || update);
wire saving = present && loaded_track < 168 && save_seen != save_s;
wire background = transfer == SD_FILL;
wire abandon_read = obsolete || (background && (seeking || saving));
wire [13:0] track_limit = {track_blocks, 8'b0};
wire [13:0] save_limit = {request_blocks, 8'b0} - 14'd2;
wire [13:0] save_len = dma_len > save_limit ? save_limit : dma_len;
wire [11:0] save_words = 12'(({1'b0, save_len} + 15'd9) >> 3);
wire capturing = state >= SAVE_START && state <= SAVE_WAIT;
assign busy = (state != IDLE && !background) || (!reset_s && (seeking || saving));
assign flushing = |dirty || sd_state != SD_IDLE || capturing;
assign save_ack = save_seen;
assign sd_lba = sd_state != SD_IDLE ? write_lba : {22'd1, request_freq, request_track};
assign sd_blk_cnt = sd_state != SD_IDLE ? write_blocks : request_blocks;
assign sd_rd = state == SD_READ_REQ && !sd_ack && !obsolete;
assign sd_wr = sd_state == SD_WRITE_REQ && !sd_ack && !change;
assign sd_load = (state == SD_READ_REQ || state == SD_READ_ACK) && !obsolete;
assign sd_buff_din = sd_addr_q >= {2'b0, sd_bytes} ? 8'hff :
                     sd_word[sd_addr_q[2:0]*8 +: 8];
assign ddr_write = state == SAVE_REQ;
assign ddr_req = ddr_write ? !change :
                 !abandon_read && (state == HEADER_REQ || state == OFFSET_REQ ||
                                   state == PREFIX_REQ || state == TRACK_REQ);

reg [7:0] image_tracks;
reg header_first;
reg [20:0] offset;
reg [63:0] previous_word;
reg have_previous;
reg [10:0] buf_word;
reg [11:0] input_left, output_words;
reg [5:0] burst_left;

wire [31:0] track_offset = request_track[0] ? ddr_data[31:0] : ddr_data[63:32];
wire [15:0] table_end = 16'd12 + {5'b0, image_tracks, 3'b0};
wire [2:0] align = offset[2:0];
wire [5:0] shift = {align, 3'b0};
wire [63:0] aligned_word = align == 0 ? ddr_data :
                          (previous_word >> shift) | (ddr_data << (7'd64 - {1'b0, shift}));
wire [15:0] disk_len = 16'(aligned_word);
wire [15:0] prefix_len = align == 7 ? disk_len : 16'(ddr_data >> shift);
wire [16:0] track_bytes = {1'b0, prefix_len} + 17'd2;
wire [16:0] aligned_bytes = track_bytes + {14'b0, align};
wire [11:0] input_words = 12'((aligned_bytes + 17'd7) >> 3);
wire publish_word = state == TRACK_DATA && ddr_valid && (align == 0 || have_previous);

assign dma_addr = {buf_word, 3'b0};
assign dma_wr = !obsolete && !background &&
                (publish_word || state == TRACK_TAIL || state == EMPTY_TRACK);
assign dma_data = state == EMPTY_TRACK ? 64'd0 :
                  state == TRACK_TAIL ? previous_word >> shift : aligned_word;
assign ddr_pack_we = state == SAVE_PACK && !change;
assign ddr_pack_addr = buf_word[4:0];
assign ddr_pack_data = buf_word == 0 ? {dma_q[63:16], 2'b0, capture_len} : dma_q;

always @(posedge clk) begin
	sd_addr_d <= sd_buff_addr;
	sd_addr_q <= sd_addr_d;
	sd_word <= sd_buffer[sd_addr_d[13:3]];
	if (!abandon_read && background && publish_word) sd_buffer[buf_word] <= aligned_word;
end

always @(posedge clk) begin
	// Main owns the SD buffer through the falling edge of its acknowledge.
	// An ordinary drive reset keeps pending writes for the same mounted disk.
	case (sd_state)
		SD_WRITE_REQ: if (sd_ack) sd_state <= SD_WRITE_ACK;
		              else if (change) sd_state <= SD_IDLE;
		SD_WRITE_ACK: if (!sd_ack) sd_state <= SD_IDLE;
		default:;
	endcase

	if (change) begin
		present <= gcr_image && |img_size;
		allow_dma <= DRIVE < 2 && gcr_image && |img_size &&
		             (!raw_image || img_size <= IMAGE_SPACE);
		image_limit <= raw_image ? img_size : IMAGE_SPACE;
		shadow_valid <= 0;
		dirty <= 0;
		scan_track <= 0;
		loaded_track <= '1;
		save_seen <= save_s;
		update <= 1;
	end else if (reset_s) begin
		loaded_track <= '1;
		save_seen <= save_s;
		update <= 1;
	end

	// Accepted bridge writes drain before the next request can use the slot.
	if (change && capturing) state <= IDLE;
	else case (state)
		IDLE: if (!reset_s && !change) begin
			if (saving) begin
				request_track <= loaded_track;
				request_blocks <= track_blocks;
				save_seen <= save_s;
				transfer <= SHADOW_READ;
				ddr_addr <= SHADOW_BASE + {10'd0, loaded_track, 11'b0};
				buf_word <= 0;
				state <= SAVE_START;
			end else if (seeking) begin
				request_track <= track_s;
				request_freq <= freq_s;
				request_blocks <= track_blocks;
				update <= 0;
				buf_word <= 0;
				transfer <= IMAGE_READ;
				if (track_s < 168 && shadow_valid[track_s]) begin
					transfer <= SHADOW_READ;
					offset <= 0;
					ddr_addr <= SHADOW_BASE + {10'd0, track_s, 11'b0};
					ddr_words <= 1;
					state <= PREFIX_REQ;
				end else if (allow_dma && track_s < 168) begin
					ddr_addr <= IMAGE_BASE;
					ddr_words <= 2;
					state <= HEADER_REQ;
				end else state <= SD_READ;
			end else begin
				save_seen <= save_s;
				if (sd_state == SD_IDLE && !sd_ack && |dirty) begin
					scan_track <= scan_track == 167 ? 8'd0 : scan_track + 1'd1;
					if (dirty[scan_track]) begin
						request_track <= scan_track;
						{request_blocks, request_freq} <= shadow_sd[scan_track];
						transfer <= SD_FILL;
						offset <= 0;
						buf_word <= 0;
						ddr_addr <= SHADOW_BASE + {10'd0, scan_track, 11'b0};
						ddr_words <= 1;
						state <= PREFIX_REQ;
					end
				end
			end
		end

		SD_READ: begin
			if (obsolete) state <= IDLE;
			else if (sd_state == SD_IDLE && !sd_ack) state <= SD_READ_REQ;
		end
		SD_READ_REQ: begin
			if (sd_ack) state <= SD_READ_ACK;
			else if (obsolete) state <= IDLE;
		end
		SD_READ_ACK: if (!sd_ack) begin
			if (!obsolete) loaded_track <= request_track;
			state <= IDLE;
		end

		HEADER_REQ, OFFSET_REQ, PREFIX_REQ, TRACK_REQ: begin
			if (abandon_read) state <= IDLE;
			else if (ddr_ready) begin
				case (state)
					HEADER_REQ: begin
						header_first <= 1;
						state <= HEADER_DATA;
					end
					OFFSET_REQ: state <= OFFSET_DATA;
					PREFIX_REQ: begin
						have_previous <= 0;
						state <= PREFIX_DATA;
					end
					TRACK_REQ: begin
						burst_left <= ddr_words;
						state <= TRACK_DATA;
					end
					default:;
				endcase
			end
		end

		HEADER_DATA: if (ddr_valid) begin
			image_tracks <= ddr_data[15:8];
			header_first <= 0;
			// The first word is the signature. The second holds the version
			// and track count directly before the first track offset.
			if (header_first)
				have_previous <= ddr_data == 64'h313435312d524347 ||
				                 ddr_data == 64'h313735312d524347;
			else if (obsolete) state <= IDLE;
			else if (!have_previous || ddr_data[7:0] != 0 ||
			         (ddr_data[15:8] != 84 && ddr_data[15:8] != 168) ||
			         image_limit < (32'd12 + {21'b0, ddr_data[15:8], 3'b0})) state <= SD_READ;
			else if (request_track >= ddr_data[15:8]) state <= EMPTY_TRACK;
			else begin
				ddr_addr <= IMAGE_BASE + ((29'd12 + {19'b0, request_track, 2'b0}) >> 3);
				ddr_words <= 1;
				state <= OFFSET_REQ;
			end
		end

		OFFSET_DATA: if (ddr_valid) begin
			if (obsolete) state <= IDLE;
			else if (track_offset == 0) state <= EMPTY_TRACK;
			else if (track_offset < {16'b0, table_end} ||
			         track_offset > image_limit - 32'd2) state <= SD_READ;
			else begin
				offset <= track_offset[20:0];
				ddr_addr <= IMAGE_BASE + {11'b0, track_offset[20:3]};
				ddr_words <= track_offset[2:0] == 7 ? 6'd2 : 6'd1;
				state <= PREFIX_REQ;
			end
		end

		PREFIX_DATA: if (ddr_valid) begin
			previous_word <= ddr_data;
			have_previous <= 1;
			if (align != 7 || have_previous) begin
				if (abandon_read) state <= IDLE;
				else if (transfer == IMAGE_READ &&
				         (track_bytes > {3'b0, track_limit} ||
				          track_bytes > 17'(TRACK_BUF_LEN) ||
				          ({11'b0, offset} + {15'b0, track_bytes}) > image_limit)) state <= SD_READ;
				else if (transfer == IMAGE_READ && prefix_len == 0) state <= EMPTY_TRACK;
				else begin
					input_left <= input_words;
					output_words <= 12'((track_bytes + 17'd7) >> 3);
					if (transfer == IMAGE_READ) ddr_addr <= IMAGE_BASE + {11'b0, offset[20:3]};
					if (background) sd_bytes <= track_bytes[13:0];
					ddr_words <= input_words > 32 ? 6'd32 : input_words[5:0];
					have_previous <= 0;
					state <= TRACK_REQ;
				end
			end
		end

		TRACK_DATA: if (ddr_valid) begin
			previous_word <= ddr_data;
			have_previous <= 1;
			input_left <= input_left - 1'd1;
			burst_left <= burst_left - 1'd1;
			if (publish_word) buf_word <= buf_word + 1'd1;
			ddr_addr <= ddr_addr + 1'd1;

			if (burst_left == 1) begin
				if (abandon_read) state <= IDLE;
				else if (input_left != 1) begin
					ddr_words <= input_left > 32 ? 6'd32 : 6'(input_left - 1'd1);
					state <= TRACK_REQ;
				end else if ({1'b0, buf_word} + {11'b0, publish_word} < output_words)
					state <= TRACK_TAIL;
				else begin
					if (background) begin
						write_lba <= {22'd1, request_freq, request_track};
						write_blocks <= request_blocks;
						// A later snapshot of this track will set its dirty bit
						// again even while Main reads this copy.
						dirty[request_track] <= 0;
						sd_state <= SD_WRITE_REQ;
					end else loaded_track <= request_track;
					state <= IDLE;
				end
			end
		end

		TRACK_TAIL, EMPTY_TRACK: begin
			if (!obsolete) begin
				loaded_track <= request_track;
			end
			state <= IDLE;
		end

		// Freeze the head RAM only while taking the DDRAM snapshot. The
		// two registered RAM cycles elapse before each word enters the bridge.
		SAVE_START: begin
			capture_len <= save_len;
			request_freq <= dma_freq;
			input_left <= save_words;
			ddr_words <= save_words > 32 ? 6'd32 : save_words[5:0];
			burst_left <= save_words > 32 ? 6'd32 : save_words[5:0];
			state <= SAVE_FETCH;
		end
		SAVE_FETCH: state <= SAVE_PIPE;
		SAVE_PIPE: state <= SAVE_PACK;
		SAVE_PACK: begin
			buf_word <= buf_word + 1'd1;
			input_left <= input_left - 1'd1;
			burst_left <= burst_left - 1'd1;
			if (burst_left == 1) state <= SAVE_REQ;
			else state <= SAVE_FETCH;
		end
		SAVE_REQ: if (ddr_ready) state <= SAVE_WAIT;
		SAVE_WAIT: if (ddr_ready) begin
			if (input_left == 0) begin
				shadow_valid[request_track] <= 1;
				dirty[request_track] <= 1;
				shadow_sd[request_track] <= {request_blocks, request_freq};
				state <= IDLE;
			end else begin
				ddr_addr <= ddr_addr + {23'b0, ddr_words};
				ddr_words <= input_left > 32 ? 6'd32 : input_left[5:0];
				burst_left <= input_left > 32 ? 6'd32 : input_left[5:0];
				state <= SAVE_FETCH;
			end
		end
		default: state <= IDLE;
	endcase

end

endmodule
