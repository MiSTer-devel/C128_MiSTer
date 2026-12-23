// One outstanding transfer per drive. The request and completion toggles
// transfer ownership of the command and its 32-word buffers between clocks.
module iec_ddram_bridge
(
	input clk_sys,
	input req,
	input [28:0] addr,
	input [5:0] words,
	input write,
	input pack_we,
	input [4:0] pack_addr,
	input [63:0] pack_data,
	output ready,
	output reg valid = 0,
	output reg [63:0] data,

	input clk_video,
	output ddr_rd,
	output ddr_we,
	output reg [28:0] ddr_addr,
	output [7:0] ddr_burst,
	output reg [63:0] ddr_wdata,
	input ddr_busy,
	input ddr_ready,
	input [63:0] ddr_data
);

reg request = 0, complete = 0;
(* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED" *)
reg [1:0] request_sync = 0, complete_sync = 0;
reg [28:0] request_addr;
reg request_write;
reg [5:0] count;
reg [4:0] read_pos = 0, write_pos = 0;
reg [5:0] words_left;
reg [63:0] response[32];
reg [63:0] write_buffer[32];

typedef enum bit [1:0] {IDLE, WAIT_DATA, STREAM} source_state_t;
source_state_t source_state = IDLE;
assign ready = source_state == IDLE;

always @(posedge clk_sys) begin
	complete_sync <= {complete_sync[0], complete};
	data <= response[read_pos];
	valid <= source_state == STREAM;
	if (pack_we) write_buffer[pack_addr] <= pack_data;

	case (source_state)
		IDLE: if (req) begin
			request_addr <= addr;
			request_write <= write;
			count <= words;
			request <= ~request;
			source_state <= WAIT_DATA;
		end
		WAIT_DATA: if (complete_sync[1] == request) begin
			read_pos <= 0;
			if (request_write) source_state <= IDLE;
			else source_state <= STREAM;
		end
		STREAM: begin
			read_pos <= read_pos + 1'd1;
			if ({1'b0, read_pos} == count - 1'd1) source_state <= IDLE;
		end
		default: source_state <= IDLE;
	endcase
end

typedef enum bit [2:0] {POLL, ISSUE, COLLECT, PRIME_WRITE, WRITE_WORD} video_state_t;
video_state_t video_state = POLL;
assign ddr_rd = video_state == ISSUE;
assign ddr_we = video_state == WRITE_WORD;
// Each write beat arbitrates independently, so video can run between them.
assign ddr_burst = ddr_we ? 8'd1 : {2'b0, count};
wire write_accepted = ddr_we && !ddr_busy;

always @(posedge clk_video) begin
	request_sync <= {request_sync[0], request};
	ddr_wdata <= write_buffer[write_pos + {4'b0, write_accepted}];
	case (video_state)
		POLL: if (request_sync[1] != complete) begin
			ddr_addr <= request_addr;
			write_pos <= 0;
			words_left <= count;
			if (request_write) video_state <= PRIME_WRITE;
			else video_state <= ISSUE;
		end
		ISSUE: if (!ddr_busy) video_state <= COLLECT;
		COLLECT: if (ddr_ready) begin
			response[write_pos] <= ddr_data;
			write_pos <= write_pos + 1'd1;
			words_left <= words_left - 1'd1;
			if (words_left == 1) begin
				complete <= request_sync[1];
				video_state <= POLL;
			end
		end
		PRIME_WRITE: video_state <= WRITE_WORD;
		WRITE_WORD: if (write_accepted) begin
			write_pos <= write_pos + 1'd1;
			ddr_addr <= ddr_addr + 1'd1;
			words_left <= words_left - 1'd1;
			if (words_left == 1) begin
				complete <= request_sync[1];
				video_state <= POLL;
			end
		end
		default: video_state <= POLL;
	endcase
end

endmodule

// An accepted read owns the return bus until all beats arrive. Alternate
// between video and drives when both want DDRAM, and rotate between drives.
// A waiting video command can be delayed by at most one 32-word drive burst.
module iec_ddram_arbiter #(parameter DRIVES=2)
(
	input clk,
	input video_rd, video_we,
	input [28:0] video_addr,
	input [7:0] video_burst, video_be,
	input [63:0] video_data,
	output video_busy, video_ready,

	input [DRIVES-1:0] drive_rd, drive_we,
	input [DRIVES-1:0][28:0] drive_addr,
	input [DRIVES-1:0][7:0] drive_burst,
	input [DRIVES-1:0][63:0] drive_data,
	output [DRIVES-1:0] drive_busy, drive_ready,

	input ddr_busy, ddr_ready,
	output ddr_rd, ddr_we,
	output [28:0] ddr_addr,
	output [7:0] ddr_burst, ddr_be,
	output [63:0] ddr_data
);

localparam DRIVE_BITS = DRIVES > 1 ? $clog2(DRIVES) : 1;
typedef enum bit [1:0] {CHOOSE, COMMAND, RETURN_DATA} state_t;
state_t state = CHOOSE;
reg owner_video;
reg [DRIVE_BITS-1:0] owner_drive, next_drive = 0;
reg prefer_video = 1;
reg [7:0] remaining;
reg [DRIVE_BITS-1:0] selected_drive;
reg drive_pending;

always_comb begin
	selected_drive = next_drive;
	drive_pending = 0;
	for (int i = 0; i < DRIVES; i = i + 1) begin
		if (!drive_pending && (drive_rd[selected_drive] || drive_we[selected_drive]))
			drive_pending = 1;
		if (!drive_pending)
			selected_drive = selected_drive == DRIVE_BITS'(DRIVES-1) ? '0 : selected_drive + 1'd1;
	end
end

assign video_busy = !(state == COMMAND && owner_video) || ddr_busy;
assign video_ready = state == RETURN_DATA && owner_video && ddr_ready;
generate
genvar i;
for (i = 0; i < DRIVES; i = i + 1) begin : clients
	assign drive_busy[i] = !(state == COMMAND && !owner_video && owner_drive == i) || ddr_busy;
	assign drive_ready[i] = state == RETURN_DATA && !owner_video && owner_drive == i && ddr_ready;
end
endgenerate

assign ddr_rd = state == COMMAND && (owner_video ? video_rd : drive_rd[owner_drive]);
assign ddr_we = state == COMMAND && (owner_video ? video_we : drive_we[owner_drive]);
assign ddr_addr = owner_video ? video_addr : drive_addr[owner_drive];
assign ddr_burst = owner_video ? video_burst : drive_burst[owner_drive];
assign ddr_be = owner_video ? video_be : 8'hff;
assign ddr_data = owner_video ? video_data : drive_data[owner_drive];

always @(posedge clk) begin
	case (state)
		CHOOSE: begin
			if ((video_rd || video_we) && (prefer_video || !drive_pending)) begin
				owner_video <= 1;
				prefer_video <= 0;
				state <= COMMAND;
			end else if (drive_pending) begin
				owner_video <= 0;
				owner_drive <= selected_drive;
				next_drive <= selected_drive == DRIVE_BITS'(DRIVES-1) ? '0 : selected_drive + 1'd1;
				prefer_video <= 1;
				state <= COMMAND;
			end
		end
		COMMAND: if (!ddr_busy) begin
			if (ddr_rd) begin
				remaining <= ddr_burst;
				state <= RETURN_DATA;
			end else state <= CHOOSE;
		end
		RETURN_DATA: if (ddr_ready) begin
			remaining <= remaining - 1'd1;
			if (remaining == 1) state <= CHOOSE;
		end
		default: state <= CHOOSE;
	endcase
end

endmodule
