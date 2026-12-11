// Copyright (C) 2026 Rodimus
// mb88sv: Fujitsu MB88xx 4-bit MCU for the fleet (mb88sv_core + internal timer prescaler + port mapping).
// Drop-in for the old `mb88` module: same parameters and ports (swap = change the module name).
//   IRQ_ENTRY_STALL  ce of interrupt entry after the at-fetch entry (0; Namco 54xx = 3)
//   IRQ_AFTER_INSN   1 = interrupt after the instruction, 3-ce entry (Arabian); 0 = at fetch
//   ram_clr          hold with reset_n low to clear data RAM and stack (power-on); else tie 1'b0
// Not modelled (outputs inactive): serial transmit / SC / TO pins, standby.

module mb88sv #(parameter IRQ_ENTRY_STALL = 0, parameter IRQ_AFTER_INSN = 0)
(
    input  wire        clock,
    input  wire        ena,            // one machine cycle
    input  wire        reset_n,
    input  wire        ram_clr,

    input  wire [3:0]  r0_port_in,  r1_port_in,  r2_port_in,  r3_port_in,
    output wire [3:0]  r0_port_out, r1_port_out, r2_port_out, r3_port_out,
    input  wire [3:0]  k_port_in,
    output wire [3:0]  ol_port_out, oh_port_out,
    output wire        o_wr,           // one ena pulse on every OUTO
    output wire [3:0]  p_port_out,

    input  wire        stby_n,
    input  wire        tc_n,
    input  wire        irq_n,
    input  wire        sc_in_n,
    input  wire        si_n,
    output wire        sc_out_n,
    output wire        so_n,
    output wire        to_n,

    output wire [10:0] rom_addr,
    input  wire [7:0]  rom_data
);

wire [15:0] r_out;
wire [7:0]  o_out;
assign {r3_port_out, r2_port_out, r1_port_out, r0_port_out} = r_out;
assign {oh_port_out, ol_port_out} = o_out;
assign sc_out_n = 1'b1;
assign so_n     = 1'b1;
assign to_n     = 1'b1;

// internal timer clock: one tick per 32 machine cycles (free-running; the core gates it with PIO bit 7)
reg [4:0] tpre;
reg       ttick;
always @(posedge clock) begin
    if (!reset_n) begin tpre <= 5'd0; ttick <= 1'b0; end
    else begin
        ttick <= ena & (tpre == 5'd31);
        if (ena) tpre <= tpre + 5'd1;
    end
end

mb88sv_core #(.IRQ_ENTRY_STALL(IRQ_ENTRY_STALL), .IRQ_AFTER_INSN(IRQ_AFTER_INSN)) core (
    .clk(clock), .ce(ena), .reset_n(reset_n), .ram_clr(ram_clr), .ena_timer(ttick),
    .prog_addr(rom_addr), .prog_data(rom_data),
    .k_in(k_port_in), .r_in({r3_port_in, r2_port_in, r1_port_in, r0_port_in}), .r_out(r_out), .p_out(p_port_out),
    .o_out(o_out), .o_wr(o_wr), .si_in(si_n), .so_out(), .irq_n(irq_n), .tc_in(tc_n),
    .int_req(1'b0), .int_vec(6'd0),
    .dbg_pc(), .dbg_fetch_pc(), .dbg_a(), .dbg_x(), .dbg_y(), .dbg_st(), .dbg_zf(), .dbg_cf(), .dbg_retire(),
    .dbg_int_ack(), .dbg_illegal(), .dbg_ram()
);

// verilator lint_off UNUSED
wire _unused = &{1'b0, stby_n, sc_in_n};
// verilator lint_on UNUSED
endmodule
