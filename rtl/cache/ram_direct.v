// No L2: the CPU's 64-bit memory port straight to DDR3, in place of l2_cache (same ports).
// Every request is one registered DDR3 Avalon request: reads with the CPU's burst count (a
// 128-byte line fill = 16 beats, the data passed to the CPU as it comes), writes one beat
// each, back to back. DISABLE (ao486's L2 off) has nothing to turn off and is ignored. Kept
// from l2_cache: the VGA byte bus FSM (A0000-BFFFF unless VGA_FB_EN, then the framebuffer
// segments in DDR3), ROM write protection (C0000-FFFFF, the shared-folder window CE000-CFFFF
// writable once enabled), reads above the RAM return 0.
// CPU_IDLE / CPU_BUSY: a request is taken when CPU_IDLE and not CPU_BUSY.
// Line fills (reads of LW words; nothing is prefetched or buffered here) come critical word
// first: a fill whose address is not the line's first word wraps around the line, as two DDR3
// reads (the requested word to the line's end, then the line's start), the second one
// requested right after the first.
`ifndef RD_LW
`define RD_LW 16
`endif
module ram_direct #(parameter ADDRBITS = 24,
                    parameter LW = `RD_LW)     // 64-bit words per CPU cache line (8: 64 bytes, 16: 128 bytes;
                               // Tetrium's LINE_B / 8)
(
	input         CLK,
	input         RESET,

	input         DISABLE,

	input  [28:0] CPU_ADDR,
	input  [63:0] CPU_DIN,
	output [63:0] CPU_DOUT,
	output        CPU_DOUT_READY,
	input   [7:0] CPU_BE,
	output        CPU_IDLE,
	input   [4:0] CPU_BURSTCNT,
	output        CPU_BUSY,
	input         CPU_RD,
	input         CPU_WE,

	output [ADDRBITS:0] DDRAM_ADDR,
	output [63:0] DDRAM_DIN,
	input  [63:0] DDRAM_DOUT,
	input         DDRAM_DOUT_READY,
	output  [7:0] DDRAM_BE,
	output  [7:0] DDRAM_BURSTCNT,
	input         DDRAM_BUSY,
	output        DDRAM_RD,
	output        DDRAM_WE,

	output [16:0] VGA_ADDR,
	input   [7:0] VGA_DIN,
	output  [7:0] VGA_DOUT,
	input   [2:0] VGA_MODE,
	output        VGA_RD,
	output        VGA_WE,

	input   [5:0] VGA_WR_SEG,
	input   [5:0] VGA_RD_SEG,
	input         VGA_FB_EN,

	input         uma_ram
);

localparam [3:0]
	IDLE          = 1,
	FAKEREAD      = 3,     // above the RAM: zeros, one beat per cycle
	RAMREAD       = 4,     // DDR3 read in flight
	VGAREAD       = 6,
	VGAWAIT       = 7,
	VGABYTECHECK  = 8,
	VGAWRITE      = 9;

reg   [3:0] state;

reg  [ADDRBITS:0] ram_addr;
reg   [7:0] ram_burstcnt;
reg         ram_rd;
reg         ram_we;
reg  [63:0] ram_din;
reg   [7:0] ram_be;
reg   [4:0] burst_left;
reg         wp_pend;       // wrapped fill: the line's start still to request ...
reg   [3:0] wp_cnt;        // ... words
localparam LWB = $clog2(LW);

reg         shr_rgn_en;

reg         vga_ram;       // CPU_DOUT from the VGA / zero path
reg         vga_rdy;
reg  [31:0] vga_data;
reg  [31:0] vga_data_r;
reg   [3:0] vga_be;
reg   [2:0] vga_bcnt;
reg   [1:0] vga_ba;
reg         vga_wr;
reg         vga_re;
reg  [14:0] vga_wa;
reg   [1:0] vga_mask;
reg   [1:0] vga_cmp;
reg  [31:0] vga_next_data;
reg   [3:0] vga_next_be;

assign DDRAM_BURSTCNT = ram_burstcnt;
assign DDRAM_ADDR     = ram_addr;
assign DDRAM_RD       = ram_rd;
assign DDRAM_DIN      = ram_din;
assign DDRAM_BE       = ram_be;
assign DDRAM_WE       = ram_we;

// the DDR3 request register is empty or handed over at this edge
wire out_free = ~(ram_rd | ram_we) | ~DDRAM_BUSY;
wire take     = (state == IDLE) & out_free;

assign CPU_IDLE       = (state == IDLE);
assign CPU_BUSY       = ~take;
assign CPU_DOUT       = vga_ram ? {vga_data_r, vga_data_r} : DDRAM_DOUT;
assign CPU_DOUT_READY = vga_rdy | ((state == RAMREAD) & DDRAM_DOUT_READY);

assign VGA_DOUT       = vga_data[7:0];
assign VGA_WE         = vga_wr & vga_be[0];
assign VGA_RD         = vga_re & vga_be[0];
assign VGA_ADDR       = {vga_wa, vga_ba};

always @(posedge CLK) begin
	case (VGA_MODE)
		3'b100:  begin vga_mask <= 2'b00; vga_cmp <= 2'b00; end   // 128K
		3'b101:  begin vga_mask <= 2'b10; vga_cmp <= 2'b00; end   // lower 64K
		3'b110:  begin vga_mask <= 2'b11; vga_cmp <= 2'b10; end   // 3rd 32K
		3'b111:  begin vga_mask <= 2'b11; vga_cmp <= 2'b11; end   // top 32K
		default: begin vga_mask <= 2'b00; vga_cmp <= 2'b11; end   // VGA RAM disabled
	endcase
end

wire        hi32     = ~|CPU_BE[3:0];
wire [29:0] CPU_A32  = {CPU_ADDR, hi32};
wire [31:0] CPU_D32  = hi32 ? CPU_DIN[63:32] : CPU_DIN[31:0];
wire  [3:0] CPU_BE32 = hi32 ? CPU_BE[7:4] : CPU_BE[3:0];

wire ram_rgn = !CPU_A32[29:ADDRBITS+2];                                                       // below 256MB
wire rom_rgn = uma_ram ? (CPU_A32[ADDRBITS+1:14] == 'hC) || (CPU_A32[ADDRBITS+1:14] == 'hF)  // C0000-CFFFF, F0000-FFFFF
                       : (CPU_A32[ADDRBITS+1:16] == 'h3);                                     // C0000-FFFFF
wire vga_rgn = (CPU_A32[ADDRBITS+1:15] == 'h5)  && ((CPU_A32[14:13] & vga_mask) == vga_cmp); // A0000-BFFFF (by VGA_MODE)
wire shr_rgn = (CPU_A32[ADDRBITS+1:11] == 'h67) && shr_rgn_en;                                // CE000-CFFFF (shared folder)

always @(posedge CLK) begin
	vga_rdy <= 1'b0;

	if (RESET) begin
		state      <= IDLE;
		ram_rd     <= 1'b0;
		ram_we     <= 1'b0;
		vga_wr     <= 1'b0;
		vga_re     <= 1'b0;
		vga_ram    <= 1'b0;
		shr_rgn_en <= 1'b0;
		wp_pend    <= 1'b0;
	end
	else begin
		if (~DDRAM_BUSY) begin
			ram_rd <= 1'b0;
			ram_we <= 1'b0;
		end

		if (take && CPU_WE && (CPU_A32 == 'h33800) && (CPU_D32[15:0] == 'hA345)) shr_rgn_en <= 1'b1;

		case (state)
			IDLE:
				begin
					vga_wr <= 1'b0;
					vga_re <= 1'b0;
					if (take) begin
						ram_addr      <= CPU_ADDR[ADDRBITS:0];
						ram_burstcnt  <= {3'd0, CPU_BURSTCNT};
						burst_left    <= CPU_BURSTCNT;
						ram_din       <= CPU_DIN;
						ram_be        <= CPU_BE;

						vga_wa        <= CPU_A32[14:0];
						vga_bcnt      <= 3;
						vga_next_data <= CPU_D32;
						vga_next_be   <= CPU_BE32;
						vga_ba        <= 2'b00;
						vga_be        <= CPU_BE32;

						if (CPU_RD) begin
							if (~ram_rgn) begin
								vga_ram    <= 1'b1;
								vga_data_r <= 32'd0;
								state      <= FAKEREAD;
							end
							else if (vga_rgn & ~VGA_FB_EN) begin
								vga_re <= 1'b1;
								state  <= VGAWAIT;
							end
							else begin
								vga_ram <= 1'b0;
								ram_rd  <= 1'b1;
								state   <= RAMREAD;
								if (vga_rgn) ram_addr[24:13] <= {6'b111110, VGA_RD_SEG};
								if (CPU_BURSTCNT == LW && |CPU_ADDR[LWB-1:0]) begin
									ram_burstcnt <= LW - CPU_ADDR[LWB-1:0];
									wp_pend      <= 1'b1;
									wp_cnt       <= CPU_ADDR[LWB-1:0];
								end
							end
						end
						else if (CPU_WE & (~rom_rgn | shr_rgn) & ram_rgn) begin
							if (vga_rgn & ~VGA_FB_EN) state <= VGABYTECHECK;
							else begin
								ram_we <= 1'b1;
								if (vga_rgn) ram_addr[24:13] <= {6'b111110, VGA_WR_SEG};
							end
						end
					end
				end

			RAMREAD:
				begin
					if (wp_pend && ram_rd && ~DDRAM_BUSY) begin
						ram_rd       <= 1'b1;
						ram_addr     <= {ram_addr[ADDRBITS:LWB], {LWB{1'b0}}};
						ram_burstcnt <= wp_cnt;
						wp_pend      <= 1'b0;
					end
					if (DDRAM_DOUT_READY) begin
						burst_left <= burst_left - 1'd1;
						if (burst_left == 5'd1) state <= IDLE;
					end
				end

			FAKEREAD:
				begin
					vga_rdy    <= 1'b1;
					burst_left <= burst_left - 1'd1;
					if (burst_left == 5'd1) state <= IDLE;
				end

			VGAWAIT:
				state <= VGAREAD;

			VGAREAD:
				begin
					vga_ram  <= 1'b1;
					vga_bcnt <= vga_bcnt - 1'd1;
					vga_be   <= {1'b0, vga_be[3:1]};
					vga_ba   <= vga_ba + 1'd1;
					vga_data <= {VGA_DIN, vga_data[31:8]};
					state    <= VGAWAIT;

					if (!vga_bcnt) begin
						vga_rdy    <= 1'b1;
						vga_data_r <= {VGA_DIN, vga_data[31:8]};
						if (burst_left > 1) begin
							vga_wa      <= vga_wa + 1'd1;
							vga_ba      <= 2'b00;
							vga_bcnt    <= 3;
							vga_be      <= 4'b1111;
							burst_left  <= burst_left - 1'd1;
						end
						else begin
							state <= IDLE;
						end
					end
				end

			VGABYTECHECK:
				begin
					state  <= VGAWRITE;
					vga_wr <= 1'b1;
					if (!vga_next_be[2:0]) begin
						vga_data <= {24'h000000, vga_next_data[31:24]};
						vga_be   <= {3'b000, vga_next_be[3]};
						vga_ba   <= 2'b11;
					end
					else if (!vga_next_be[1:0]) begin
						vga_data <= {16'h0000, vga_next_data[31:16]};
						vga_be   <= {2'b00, vga_next_be[3:2]};
						vga_ba   <= 2'b10;
					end
					else if (!vga_next_be[0]) begin
						vga_data <= {8'h00, vga_next_data[31:8]};
						vga_be   <= {1'b0, vga_next_be[3:1]};
						vga_ba   <= 2'b01;
					end
					else begin
						vga_data <= vga_next_data;
						vga_be   <= vga_next_be;
						vga_ba   <= 2'b00;
					end
				end

			VGAWRITE:
				begin
					vga_bcnt   <= vga_bcnt - 1'd1;
					vga_be     <= {1'b0, vga_be[3:1]};
					vga_ba     <= vga_ba + 1'd1;
					vga_data   <= {8'h00, vga_data[31:8]};
					if (!vga_be[3:1]) state <= IDLE;
				end

			default: state <= IDLE;
		endcase
	end
end

endmodule
