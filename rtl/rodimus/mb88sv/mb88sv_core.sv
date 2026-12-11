// Copyright (C) 2026 Rodimus
// mb88sv_core: Fujitsu MB88xx (MB8841 / 42 / 43 / 44) 4-bit MCU core.
//
// Written from the MB88xx behaviour (Fujitsu MB8841 data sheet; MAME's mb88xx core used as the reference, never as the
// design). Drop-in for the fleet's old mb88_core: same ports, same clocking, cycle for cycle and output for output
// (proof: verify/shadow, old and new side by side). The fleet's fixes are kept as behaviour:
//   timer      internal tick = ena_timer (the wrapper's /32 of ce) with PIO bit 7; external = TC falling edge with
//              PIO bit 6 (Namco 51xx frame timer); TSTV does not clear VF when an overflow lands in the same clock
//   serial     receive shift once per ce while PIO 5-4 = 10 (internal serial clock; ce is already the machine cycle,
//              HW-confirmed on Pole Position), 4 bits -> SF + serial interrupt, SF blocks shifting, runaway guard at
//              1000 ticks re-armed by TSTS
//   O port     o_wr pulses on every OUTO (consumers re-latch on each write)
//   interrupts IRQ_AFTER_INSN = 0: taken at fetch instead of the instruction (deferred instruction's PC pushed),
//              1 ce + IRQ_ENTRY_STALL ce (54xx = 3); IRQ_AFTER_INSN = 1: after the instruction, post-instruction PC
//              pushed, entry 3 ce (instruction + entry = MAME's 1 + 3)
//   ram_clr    held with reset: data RAM and stack swept to 0 (power-on state; the FPGA is not reloaded per game)
//
// Instruction timing: one ce per instruction, two for JPA, EN, DIS, CALL, JPL (operand byte).

module mb88sv_core #(parameter IRQ_ENTRY_STALL = 0, parameter IRQ_AFTER_INSN = 0)
(
    input  wire        clk, ce, reset_n,
    input  wire        ram_clr,        // power-on: sweep RAM and stack to 0 while held (with reset_n low)
    input  wire        ena_timer,      // internal timer tick (already /32 of ce, from the wrapper)

    output wire [10:0] prog_addr,      // program ROM address {PA, PC}
    input  wire [7:0]  prog_data,      // ... its byte, same clock

    input  wire [3:0]  k_in,           // K3-K0
    input  wire [15:0] r_in,           // R0..R3 pins (4 x 4 bits)
    output reg  [15:0] r_out,          // R0..R3 output latches
    output reg  [3:0]  p_out,          // P latch
    output reg  [7:0]  o_out,          // O latch (OUTO: CF selects the high / low nibble)
    output reg         o_wr,           // one ce pulse on every OUTO
    input  wire        si_in,
    output reg         so_out,
    input  wire        irq_n, tc_in,

    input  wire        int_req,        // test: take an interrupt at the next boundary
    input  wire [5:0]  int_vec,        // ... to this vector

    output wire [10:0] dbg_pc,
    output wire [10:0] dbg_fetch_pc,
    output wire [3:0]  dbg_a, dbg_x, dbg_y,
    output wire        dbg_st, dbg_zf, dbg_cf,
    output wire        dbg_retire,
    output wire        dbg_int_ack,
    output wire        dbg_illegal,
    output wire [511:0] dbg_ram
);

// ---------------------------------------------------------------- state
reg  [5:0]  pc;                 // page offset
reg  [4:0]  pa;                 // page
reg  [3:0]  acc, xr, yr;
reg         st, zf, cf, vf, sf, ifl;
reg  [15:0] stk [0:3];          // {CF, ZF, ST, 00, PA, PC} (interrupt); {00000, PA, PC} (CALL)
reg  [1:0]  sp;
reg  [3:0]  th, tl, sb;
reg  [7:0]  pio;                // 7 int. timer, 6 ext. timer (TC), 5-4 serial, 2 ext. int, 1 timer int, 0 serial int
reg  [2:0]  pend;               // pending interrupts {external, timer, serial}
reg         in_int;
reg         tc_q;
reg  [10:0] sbcnt;
reg         s_off;              // serial runaway guard tripped
reg  [1:0]  stall;
reg  [7:0]  opl;                // the first byte of a two-byte instruction
reg  [10:0] fpc;
reg         rtr, iak;
reg  [6:0]  clra = 7'd0;

localparam [1:0] PH_OP = 2'd0, PH_ARG = 2'd1, PH_INT = 2'd2;  // opcode, operand byte, interrupt entry (after insn)
reg  [1:0]  ph;
reg  [1:0]  ient;               // PH_INT: clocks left

localparam [10:0] S_GUARD = 11'd1000;

// ---------------------------------------------------------------- combinational
wire [2:0]  irq_on  = pend & pio[2:0];
wire        irq_go  = (int_req | (|irq_on)) & ~in_int;
wire [5:0]  irq_pc  = int_req ? int_vec : irq_on[2] ? 6'h02 : irq_on[1] ? 6'h04 : 6'h06;
wire [6:0]  ea      = {xr[2:0], yr};
wire [3:0]  m;                                  // RAM nibble at X:Y
wire [3:0]  md;                                 // RAM nibble at op[2:0] (XD 0-3, XYD 4-7)
wire [7:0]  op      = prog_data;
wire [5:0]  pc1     = pc + 6'd1;                 // INCPC: PC 6 bits, carry into PA
wire [4:0]  pa1     = (pc == 6'h3F) ? pa + 5'd1 : pa;
wire [15:0] tos     = stk[sp - 2'd1];
wire        s_run   = (pio[5:4] == 2'b10) & ~s_off;
wire        t_ovf   = ena_timer & pio[7] & (tl == 4'hF) & (th == 4'hF);
wire        tick    = (ena_timer & pio[7]) | (tc_q & ~tc_in & pio[6]);
wire [3:0]  bit1    = 4'd1 << op[1:0];          // bit-number instructions (low two opcode bits)
wire [3:0]  ybit    = 4'd1 << yr[1:0];
wire [3:0]  rsel    = r_in[{yr[3:2], 2'b00} +: 4];  // the R port Y selects (bit instructions)

assign prog_addr    = {pa, pc};
assign dbg_pc       = {pa, pc};
assign dbg_fetch_pc = fpc;
assign dbg_a = acc; assign dbg_x = xr; assign dbg_y = yr;
assign dbg_st = st; assign dbg_zf = zf; assign dbg_cf = cf;
assign dbg_retire = rtr; assign dbg_int_ack = iak; assign dbg_illegal = 1'b0;
`ifdef MB88SV_DBGRAM                            // simulation only (all 128 nibbles; the RAM is an MLAB in hardware)
genvar gi;
generate for (gi = 0; gi < 128; gi = gi + 1) begin : g_ram
    assign dbg_ram[gi*4 +: 4] = u_ra.m[gi];
end endgenerate
`else
assign dbg_ram = 512'd0;
`endif

// 4-bit add / subtract with the carry out in bit 4 (MAME: ST = no carry, CF = carry)
function automatic [4:0] add4(input [3:0] a, input [3:0] b, input c);
    add4 = {1'b0, a} + {1'b0, b} + {4'd0, c};
endfunction
function automatic [4:0] sub4(input [3:0] a, input [3:0] b, input c);
    sub4 = {1'b0, a} - {1'b0, b} - {4'd0, c};
endfunction

// ---------------------------------------------------------------- data RAM write (decided from the opcode alone; the
// RAM nibble goes through one small function: timing)
wire [4:0] m_inc = {1'b0, m} + 5'd1;
wire [4:0] m_dec = {1'b0, m} - 5'd1;
reg        we;
reg  [6:0] wa;
reg  [3:0] wd;
always @* begin
    we = 1'b0; wa = ea; wd = acc;
    casez (op)
        8'h09:        begin we = 1'b1; wd = m_inc[3:0]; end         // ICM
        8'h19:        begin we = 1'b1; wd = m_dec[3:0]; end         // DCM
        8'h0A, 8'h0B, 8'h1A, 8'h1D: we = 1'b1;                      // STIC X STDC ST
        8'h2A:        begin we = 1'b1; wd = sb; end                 // STS
        8'b0011_00??: begin we = 1'b1; wd = m | bit1; end           // SBIT
        8'b0011_01??: begin we = 1'b1; wd = m & ~bit1; end          // RBIT
        8'b0101_00??: begin we = 1'b1; wa = {5'd0, op[1:0]}; end    // XD
        8'b0101_01??: begin we = 1'b1; wa = {5'd1, op[1:0]}; wd = yr; end  // XYD
        default: ;
    endcase
end
// the instruction's RAM write happens in its opcode clock (PH_OP, no stall, no interrupt taken instead)
wire       ram_we = reset_n & ce & we & (stall == 2'd0) & (ph == PH_OP) & ~((IRQ_AFTER_INSN == 0) & irq_go);
// data RAM: two copies (read at X:Y, read at op[2:0]) with one write port: the instruction's write, or the power-on
// sweep (ram_clr with reset: one nibble per clock); writes at the clock edge, reads in the same clock (old data)
wire       clr_w  = ~reset_n & ram_clr;
wire       r_we   = clr_w | ram_we;
wire [6:0] r_wa   = clr_w ? clra : wa;
wire [3:0] r_wd   = clr_w ? 4'd0 : wd;
mb88sv_ram u_ra (.clk(clk), .we(r_we), .wa(r_wa), .wd(r_wd), .ra(ea), .rd(m));
mb88sv_ram u_rb (.clk(clk), .we(r_we), .wa(r_wa), .wd(r_wd), .ra({4'd0, op[2:0]}), .rd(md));

// ---------------------------------------------------------------- one clock
reg  [4:0] t5;

always @(posedge clk) begin
    if (!reset_n) begin
        pc <= 6'd0; pa <= 5'd0; acc <= 4'd0; xr <= 4'd0; yr <= 4'd0;
        st <= 1'b1; zf <= 1'b0; cf <= 1'b0; vf <= 1'b0; sf <= 1'b0; ifl <= 1'b0;
        sp <= 2'd0; th <= 4'd0; tl <= 4'd0; sb <= 4'd0; pio <= 8'd0;
        r_out <= 16'h000F;              // R0 high during reset (data sheet), R1-R3 low
        p_out <= 4'd0; o_out <= 8'd0; so_out <= 1'b0; o_wr <= 1'b0;
        rtr <= 1'b0; iak <= 1'b0; fpc <= 11'd0; ph <= PH_OP; ient <= 2'd0; opl <= 8'd0; stall <= 2'd0;
        in_int <= 1'b0; pend <= 3'd0; tc_q <= 1'b1; sbcnt <= 11'd0; s_off <= 1'b0;
        if (ram_clr) begin              // stack and RAM survive a plain reset; ram_clr is the power-on clear
            stk[clra[1:0]] <= 16'd0;
            clra <= clra + 7'd1;
        end
    end else begin
        // ---- every clock: interrupt pin, TC edge, timer (an instruction's own writes below win this clock)
        ifl <= ~irq_n;
        if (~irq_n & ~ifl & pio[2]) pend[2] <= 1'b1;        // logical rising edge of the INT pin
        tc_q <= tc_in;
        if (tick) begin
            tl <= tl + 4'd1;
            if (tl == 4'hF) begin
                th <= th + 4'd1;
                if (th == 4'hF) begin vf <= 1'b1; pend[1] <= 1'b1; end
            end
        end

        if (ce) begin
            // ---- serial receive: one shift per machine cycle
            if (s_run) begin
                sbcnt <= sbcnt + 11'd1;
                if (sbcnt + 11'd1 >= S_GUARD) s_off <= 1'b1;
                if (!sf) begin
                    sb <= {si_in, sb[3:1]};
                    if (sbcnt + 11'd1 >= 11'd4) begin sf <= 1'b1; pend[0] <= 1'b1; end
                end
            end

            rtr <= 1'b0; iak <= 1'b0; o_wr <= 1'b0;
            t5 = 5'd0;

            if (stall != 2'd0) stall <= stall - 2'd1;
            else case (ph)
            PH_OP: if ((IRQ_AFTER_INSN == 0) && irq_go) begin
                // interrupt instead of this instruction: its own address is pushed (it runs after RTI)
                stk[sp] <= {cf, zf, st, 2'b00, pa, pc};
                sp <= sp + 2'd1;
                pa <= 5'd0; pc <= irq_pc;
                in_int <= 1'b1; st <= 1'b1; iak <= 1'b1; pend <= 3'd0;
                stall <= IRQ_ENTRY_STALL[1:0];
            end else begin
                fpc <= {pa, pc};
                pc <= pc1; pa <= pa1;
                rtr <= 1'b1;
                ph <= ((IRQ_AFTER_INSN != 0) && irq_go) ? PH_INT : PH_OP;
                ient <= 2'd3;
                casez (op)
                // -------- 00-0F
                8'h00: st <= 1'b1;                                                      // NOP
                8'h01: begin if (cf) o_out[7:4] <= acc; else o_out[3:0] <= acc; o_wr <= 1'b1; st <= 1'b1; end   // OUTO
                8'h02: begin p_out <= acc; st <= 1'b1; end                              // OUTP
                8'h03: begin r_out[{yr[1:0], 2'b00} +: 4] <= acc; st <= 1'b1; end      // OUTR
                8'h04: begin yr <= acc; st <= 1'b1; end                                 // TAY
                8'h05: begin th <= acc; st <= 1'b1; end                                 // TATH
                8'h06: begin tl <= acc; st <= 1'b1; end                                 // TATL
                8'h07: begin sb <= acc; st <= 1'b1; end                                 // TAS
                8'h08: begin t5 = add4(yr, 4'd1, 1'b0); yr <= t5[3:0]; st <= ~t5[4]; zf <= t5[3:0] == 4'd0; end      // ICY
                8'h09: begin st <= ~m_inc[4]; zf <= m_inc[3:0] == 4'd0; end                               // ICM
                8'h0A: begin t5 = add4(yr, 4'd1, 1'b0); yr <= t5[3:0]; st <= ~t5[4]; zf <= t5[3:0] == 4'd0; end // STIC
                8'h0B: begin acc <= m; zf <= m == 4'd0; st <= 1'b1; end    // X
                8'h0C: begin acc <= {acc[2:0], cf}; cf <= acc[3]; st <= ~acc[3]; zf <= {acc[2:0], cf} == 4'd0; end  // ROL
                8'h0D: begin acc <= m; zf <= m == 4'd0; st <= 1'b1; end               // L
                8'h0E: begin t5 = add4(m, acc, cf); acc <= t5[3:0]; cf <= t5[4]; st <= ~t5[4]; zf <= t5[3:0] == 4'd0; end // ADC
                8'h0F: begin acc <= acc & m; zf <= (acc & m) == 4'd0; st <= (acc & m) != 4'd0; end  // AND
                // -------- 10-1F
                8'h10: begin t5 = (cf | (acc > 4'd9)) ? add4(acc, 4'd6, 1'b0) : {1'b0, acc};    // DAA
                             acc <= t5[3:0]; cf <= t5[4]; st <= ~t5[4]; end
                8'h11: begin t5 = (cf | (acc > 4'd9)) ? add4(acc, 4'd10, 1'b0) : {1'b0, acc};   // DAS
                             acc <= t5[3:0]; cf <= t5[4]; st <= ~t5[4]; end
                8'h12: begin acc <= k_in; zf <= k_in == 4'd0; st <= 1'b1; end         // INK
                8'h13: begin acc <= r_in[{yr[1:0], 2'b00} +: 4]; zf <= r_in[{yr[1:0], 2'b00} +: 4] == 4'd0; st <= 1'b1; end // INR
                8'h14: begin acc <= yr; zf <= yr == 4'd0; st <= 1'b1; end             // TYA
                8'h15: begin acc <= th; zf <= th == 4'd0; st <= 1'b1; end             // TTHA
                8'h16: begin acc <= tl; zf <= tl == 4'd0; st <= 1'b1; end             // TTLA
                8'h17: begin acc <= sb; zf <= sb == 4'd0; st <= 1'b1; end             // TSA
                8'h18: begin t5 = sub4(yr, 4'd1, 1'b0); yr <= t5[3:0]; st <= ~t5[4]; end              // DCY
                8'h19: begin st <= ~m_dec[4]; zf <= m_dec[3:0] == 4'd0; end                               // DCM
                8'h1A: begin t5 = sub4(yr, 4'd1, 1'b0); yr <= t5[3:0]; st <= ~t5[4]; zf <= t5[3:0] == 4'd0; end // STDC
                8'h1B: begin acc <= xr; xr <= acc; zf <= xr == 4'd0; st <= 1'b1; end  // XX
                8'h1C: begin acc <= {cf, acc[3:1]}; cf <= acc[0]; st <= ~acc[0]; zf <= {cf, acc[3:1]} == 4'd0; end  // ROR
                8'h1D: begin st <= 1'b1; end                                 // ST
                8'h1E: begin t5 = sub4(m, acc, cf); acc <= t5[3:0]; cf <= t5[4]; st <= ~t5[4]; zf <= t5[3:0] == 4'd0; end // SBC
                8'h1F: begin acc <= acc | m; zf <= (acc | m) == 4'd0; st <= (acc | m) != 4'd0; end  // OR
                // -------- 20-2F
                8'h20: begin r_out[{yr[3:2], 2'b00} +: 4] <= rsel | ybit; st <= 1'b1; end          // SETR
                8'h21: begin cf <= 1'b1; st <= 1'b1; end                                // SETC
                8'h22: begin r_out[{yr[3:2], 2'b00} +: 4] <= rsel & ~ybit; st <= 1'b1; end         // RSTR
                8'h23: begin cf <= 1'b0; st <= 1'b1; end                                // RSTC
                8'h24: st <= (rsel & ybit) == 4'd0;                                     // TSTR
                8'h25: st <= ~ifl;                                                      // TSTI
                8'h26: begin st <= ~vf; if (!t_ovf) vf <= 1'b0; end                    // TSTV (keeps a same-clock overflow)
                8'h27: begin st <= ~sf;                                                 // TSTS
                             if (sf) begin if (sbcnt >= S_GUARD) s_off <= 1'b0; sbcnt <= 11'd0; end
                             sf <= 1'b0; end
                8'h28: st <= ~cf;                                                       // TSTC
                8'h29: st <= ~zf;                                                       // TSTZ
                8'h2A: begin zf <= sb == 4'd0; st <= 1'b1; end    // STS
                8'h2B: begin sb <= m; zf <= m == 4'd0; st <= 1'b1; end                // LS
                8'h2C: begin sp <= sp - 2'd1; pc <= tos[5:0]; pa <= tos[10:6]; st <= 1'b1; end         // RTS
                8'h2D: begin acc <= 4'd0 - acc; st <= (4'd0 - acc) != 4'd0; end      // NEG
                8'h2E: begin t5 = sub4(m, acc, 1'b0); cf <= t5[4]; st <= t5[3:0] != 4'd0; zf <= t5[3:0] == 4'd0; end      // C
                8'h2F: begin acc <= acc ^ m; st <= (acc ^ m) != 4'd0; zf <= (acc ^ m) == 4'd0; end  // EOR
                // -------- 30-3F
                8'b0011_00??: begin st <= 1'b1; end          // SBIT
                8'b0011_01??: begin st <= 1'b1; end         // RBIT
                8'b0011_10??: st <= (m & bit1) == 4'd0;                                 // TBIT
                8'h3C: begin sp <= sp - 2'd1; pc <= tos[5:0]; pa <= tos[10:6];         // RTI
                             st <= tos[13]; zf <= tos[14]; cf <= tos[15]; in_int <= 1'b0; end
                8'h3D, 8'h3E, 8'h3F: begin opl <= op; rtr <= 1'b0; ph <= PH_ARG; end   // JPA EN DIS: operand next
                // -------- 40-5F
                8'b0100_00??: begin r_out[3:0] <= r_in[3:0] | bit1; st <= 1'b1; end    // SETD (R0)
                8'b0100_01??: begin r_out[3:0] <= r_in[3:0] & ~bit1; st <= 1'b1; end   // RSTD (R0)
                8'b0100_10??: st <= (r_in[11:8] & bit1) == 4'd0;                        // TSTD (R2)
                8'b0100_11??: st <= (acc & bit1) == 4'd0;                               // TBA
                8'b0101_00??: begin acc <= md;  // XD
                                    zf <= md == 4'd0; st <= 1'b1; end
                8'b0101_01??: begin yr <= md;  // XYD
                                    zf <= md == 4'd0; st <= 1'b1; end
                8'b0101_1???: begin xr <= {1'b0, op[2:0]}; zf <= op[2:0] == 3'd0; st <= 1'b1; end   // LXI
                // -------- 60-7F
                8'b0110_????: begin opl <= op; rtr <= 1'b0; ph <= PH_ARG; end          // CALL / JPL: operand next
                8'b0111_????: begin t5 = add4(acc, op[3:0], 1'b0); acc <= t5[3:0]; cf <= t5[4]; st <= ~t5[4]; zf <= t5[3:0] == 4'd0; end  // AI
                // -------- 80-BF
                8'b1000_????: begin yr <= op[3:0]; zf <= op[3:0] == 4'd0; st <= 1'b1; end         // LYI
                8'b1001_????: begin acc <= op[3:0]; zf <= op[3:0] == 4'd0; st <= 1'b1; end        // LI
                8'b1010_????: begin t5 = sub4(op[3:0], yr, 1'b0); cf <= t5[4]; st <= t5[3:0] != 4'd0; zf <= t5[3:0] == 4'd0; end  // CYI
                8'b1011_????: begin t5 = sub4(op[3:0], acc, 1'b0); cf <= t5[4]; st <= t5[3:0] != 4'd0; zf <= t5[3:0] == 4'd0; end // CI
                // -------- C0-FF: JMP within the page (after INCPC, as the hardware)
                default: begin if (st) pc <= op[5:0]; st <= 1'b1; end
                endcase
            end
            PH_ARG: begin
                pc <= pc1; pa <= pa1;                                   // the operand byte
                rtr <= 1'b1;
                ph <= ((IRQ_AFTER_INSN != 0) && irq_go) ? PH_INT : PH_OP;
                ient <= 2'd3;
                casez (opl)
                8'h3D: begin pa <= op[4:0]; pc <= {acc, 2'b00}; st <= 1'b1; end      // JPA: PA = imm, PC = A x 4
                8'h3E: begin pio <= pio | op; st <= 1'b1; end                          // EN
                8'h3F: begin pio <= pio & ~op; st <= 1'b1; end                         // DIS
                8'b0110_0???: begin                                                     // CALL
                    if (st) begin
                        stk[sp] <= {5'd0, pa1, pc1};
                        sp <= sp + 2'd1;
                        pc <= op[5:0]; pa <= {opl[2:0], op[7:6]};
                    end
                    st <= 1'b1;
                end
                8'b0110_1???: begin if (st) begin pc <= op[5:0]; pa <= {opl[2:0], op[7:6]}; end st <= 1'b1; end  // JPL
                default: ;
                endcase
            end
            PH_INT: begin                       // IRQ_AFTER_INSN = 1: entry after the instruction, 3 ce
                if (ient == 2'd3) begin                 // entry work, then two idle ce
                    stk[sp] <= {cf, zf, st, 2'b00, pa, pc};
                    sp <= sp + 2'd1;
                    pa <= 5'd0; pc <= irq_pc;
                    in_int <= 1'b1; st <= 1'b1; iak <= 1'b1; pend <= 3'd0;
                end
                ient <= ient - 2'd1;
                if (ient == 2'd1) ph <= PH_OP;
            end
            default: ph <= PH_OP;
            endcase

        end
    end
end

// verilator lint_off UNUSED
wire _unused = &{1'b0, op[7], tos[12:11]};
// verilator lint_on UNUSED
endmodule

// 128 x 4 data RAM, one write port, asynchronous read (MLAB); a separate module so that Quartus 17 infers the MLAB
module mb88sv_ram (
    input  wire       clk,
    input  wire       we,
    input  wire [6:0] wa,
    input  wire [3:0] wd,
    input  wire [6:0] ra,
    output wire [3:0] rd
);
(* ramstyle = "MLAB, no_rw_check" *) reg [3:0] m [0:127];
always @(posedge clk) if (we) m[wa] <= wd;
assign rd = m[ra];
endmodule
