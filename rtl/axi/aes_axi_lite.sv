// AXI4-Lite slave wrapper around aes_core.
// Register map is in docs/register_map.md - keep them in sync.
//
// 32 bit data, 128 byte aperture, so addr[6:2] picks one of 32 words (we use
// 18 of them). Write and read channels each get their own little 2 state fsm.
//
// The write side waits until AWVALID and WVALID are both up and then takes
// the address and the data in the same cycle. That's legal - AXI says READY
// is allowed to depend on VALID, it's only VALID that can't wait on READY -
// and it saves holding a separate latched address. Costs a cycle if a master
// sends the address early, which I don't care about here.
//
// Everything responds OKAY. Writing to a read only register or an unmapped
// hole is accepted and thrown away. A slave is allowed to answer SLVERR here,
// I just chose not to - software is expected to poll STATUS, and one response
// path is less to get wrong.
//
// DOUT is a holding register, not a window onto the core. aes_core drives
// ciphertext straight off its state register, so reading it mid encryption
// would hand the bus a half encrypted block and reading it before the first
// block would hand it X. Capturing on the done edge means DOUT always holds
// the last completed ciphertext and reads 0 out of reset.
//
// KEY0-3 are write only: a read returns 0. A crypto core that hands its key
// back to anyone who can read the bus leaks the key to every other master
// and to any software bug that dumps the register space, so the key goes in
// and never comes out. The cost is that software can't check what it wrote,
// which is what KEY_READY plus a known answer test is for.
//
// CTRL.KEY_WIPE zeros the key everywhere it's stored: KEY0-3, the round keys
// and the AES state in the core. DIN, DOUT and CTR go too, so afterwards it's the same
// as a fresh reset. It's the one CTRL bit that works while BUSY - if you want the
// key gone you don't want to wait - and it wins over KEY_LOAD and START.
//
// CTR mode: START with CTRL.CTR set encrypts the counter in CTR0-3 instead of
// DIN, and DOUT is that xor DIN. Decrypting is the same thing again, so the
// encrypt only core can do both directions. The counter goes up by one for every
// CTR block. Only the last word (CTR3) counts, the first three stay put - that's
// the 96 bit nonce + 32 bit counter split from RFC 3686, and a 32 bit adder is
// a much shorter carry chain than a 128 bit one.
//
// awprot/arprot exist because AXI4-Lite requires them. The values are
// ignored - there's no privileged/secure split in a core this small.

`timescale 1ns / 1ps

module aes_axi_lite #(
    parameter int ADDR_WIDTH = 7
) (
    // AXI4-Lite slave
    input  logic                   s_axi_aclk,
    input  logic                   s_axi_aresetn,   // active low, AXI style

    input  logic [ADDR_WIDTH-1:0]  s_axi_awaddr,
    input  logic [2:0]             s_axi_awprot,    // required by the spec, ignored
    input  logic                   s_axi_awvalid,
    output logic                   s_axi_awready,

    input  logic [31:0]            s_axi_wdata,
    input  logic [3:0]             s_axi_wstrb,
    input  logic                   s_axi_wvalid,
    output logic                   s_axi_wready,

    output logic [1:0]             s_axi_bresp,
    output logic                   s_axi_bvalid,
    input  logic                   s_axi_bready,

    input  logic [ADDR_WIDTH-1:0]  s_axi_araddr,
    input  logic [2:0]             s_axi_arprot,    // required by the spec, ignored
    input  logic                   s_axi_arvalid,
    output logic                   s_axi_arready,

    output logic [31:0]            s_axi_rdata,
    output logic [1:0]             s_axi_rresp,
    output logic                   s_axi_rvalid,
    input  logic                   s_axi_rready,

    output logic                   irq
);

    // word offsets, i.e. addr[6:2]
    localparam logic [4:0] A_CTRL   = 5'h00;   // 0x00
    localparam logic [4:0] A_STATUS = 5'h01;   // 0x04
    localparam logic [4:0] A_KEY0   = 5'h02;   // 0x08 .. 0x14
    localparam logic [4:0] A_DIN0   = 5'h06;   // 0x18 .. 0x24
    localparam logic [4:0] A_DOUT0  = 5'h0A;   // 0x28 .. 0x34
    localparam logic [4:0] A_CTR0   = 5'h10;   // 0x40 .. 0x4C

    localparam logic [1:0] RESP_OKAY = 2'b00;

    // the register decode is addr[6:2], so anything above bit 6 is ignored -
    // the interconnect has already decoded the window by then. Consequence
    // worth knowing: with ADDR_WIDTH > 7 the 128 byte map aliases, i.e. 0x80
    // hits CTRL again.
    initial begin
        if (ADDR_WIDTH < 7)
            $fatal(1, "aes_axi_lite: ADDR_WIDTH must be >= 7 for the 128 byte map");
    end

    // core hookup
    logic         rst;
    logic         key_load, start, wipe;
    logic [127:0] key, din, plaintext, ciphertext;
    logic         key_ready, done, busy;

    assign rst = ~s_axi_aresetn;

    aes_core u_aes_core (
        .clk        (s_axi_aclk),
        .rst        (rst),
        .key_load   (key_load),
        .start      (start),
        .wipe       (wipe),
        .key        (key),
        .plaintext  (plaintext),
        .ciphertext (ciphertext),
        .key_ready  (key_ready),
        .done       (done),
        .busy       (busy)
    );

    // register file. key_w[0] is the msb word so {key_w[0..3]} lines up with
    // the hex string, see the word order section in the register map
    logic [31:0] key_w [0:3];
    logic [31:0] din_w [0:3];
    logic [31:0] ctr_w [0:3];
    logic        irq_en;
    logic        ctr_mode;      // the block being started is a CTR one

    assign key       = {key_w[0], key_w[1], key_w[2], key_w[3]};
    assign din       = {din_w[0], din_w[1], din_w[2], din_w[3]};
    assign plaintext = ctr_mode ? {ctr_w[0], ctr_w[1], ctr_w[2], ctr_w[3]} : din;
    assign irq       = done && irq_en;

    // DOUT holding register - see the note up top. done goes high on the same
    // edge state_reg takes the final round, so the cycle after the rising
    // edge ciphertext is settled and safe to latch. STATUS.DONE can't be
    // observed over the bus in under ~3 cycles, so software that polls DONE
    // and then reads DOUT always sees the captured value.
    //
    // xor_r is what gets xored into the core's output on the way: a copy of DIN
    // for a CTR block, 0 for a normal one. It's a copy so software can write the
    // next DIN while this block is still running, same as it always could.
    logic [127:0] dout_r;
    logic [127:0] xor_r;
    logic         done_d;

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            dout_r <= 128'h0;
            xor_r  <= 128'h0;
            done_d <= 1'b0;
        end else if (wipe) begin
            dout_r <= 128'h0;
            xor_r  <= 128'h0;
            done_d <= 1'b0;
        end else begin
            done_d <= done;
            if (start)
                xor_r <= ctr_mode ? din : 128'h0;
            if (done && !done_d)
                dout_r <= ciphertext ^ xor_r;
        end
    end

    // byte enables. AXI4-Lite masters are allowed to do partial writes so I
    // may as well honor wstrb instead of pretending it's always 4'hf
    function automatic logic [31:0] wr_bytes(input logic [31:0] old,
                                             input logic [31:0] nw,
                                             input logic [3:0]  strb);
        logic [31:0] r;
        for (int i = 0; i < 4; i++)
            r[8*i +: 8] = strb[i] ? nw[8*i +: 8] : old[8*i +: 8];
        return r;
    endfunction

    // ---- write channel ----

    typedef enum logic {W_IDLE, W_RESP} wstate_e;
    wstate_e wstate;

    logic       wr_fire;
    logic [4:0] wr_word;

    // the aresetn term keeps the handshake outputs low while reset is
    // asserted. the state regs clear synchronously, so without it a response
    // left pending when reset hits would keep BVALID high until the next
    // clock edge, and the spec wants VALID low during reset.
    assign wr_fire = (wstate == W_IDLE) && s_axi_awvalid && s_axi_wvalid && s_axi_aresetn;
    assign wr_word = s_axi_awaddr[6:2];

    assign s_axi_awready = wr_fire;
    assign s_axi_wready  = wr_fire;
    assign s_axi_bvalid  = (wstate == W_RESP) && s_axi_aresetn;
    assign s_axi_bresp   = RESP_OKAY;

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            wstate   <= W_IDLE;
            key_load <= 1'b0;
            start    <= 1'b0;
            wipe     <= 1'b0;
            irq_en   <= 1'b0;
            ctr_mode <= 1'b0;
            for (int i = 0; i < 4; i++) begin
                key_w[i] <= 32'h0;
                din_w[i] <= 32'h0;
                ctr_w[i] <= 32'h0;
            end
        end else begin
            // default so these come out as one cycle pulses
            key_load <= 1'b0;
            start    <= 1'b0;
            wipe     <= 1'b0;

            // the core takes the counter on this same edge, so it's free to move
            // on. a bus write can't land here, the START's response is still out
            if (start && ctr_mode)
                ctr_w[3] <= ctr_w[3] + 32'd1;

            case (wstate)
                W_IDLE: begin
                    if (wr_fire) begin
                        wstate <= W_RESP;

                        if (wr_word == A_CTRL) begin
                            // ctrl bits live in the low byte, so a master that
                            // masks it off isn't writing ctrl at all
                            if (s_axi_wstrb[0]) begin
                                irq_en <= s_axi_wdata[2];
                                // KEY_LOAD and START are ignored while the core is
                                // working, and key_load wins if software sets both
                                if (s_axi_wdata[3]) begin
                                    wipe <= 1'b1;
                                    for (int i = 0; i < 4; i++) begin
                                        key_w[i] <= 32'h0;
                                        din_w[i] <= 32'h0;
                                        ctr_w[i] <= 32'h0;
                                    end
                                end else if (!busy) begin
                                    if (s_axi_wdata[0])
                                        key_load <= 1'b1;
                                    else if (s_axi_wdata[1] && key_ready) begin
                                        start    <= 1'b1;
                                        ctr_mode <= s_axi_wdata[4];
                                    end
                                end
                            end
                        end else if (wr_word >= A_KEY0 && wr_word < A_KEY0 + 4) begin
                            key_w[2'(wr_word - A_KEY0)] <=
                                wr_bytes(key_w[2'(wr_word - A_KEY0)], s_axi_wdata, s_axi_wstrb);
                        end else if (wr_word >= A_DIN0 && wr_word < A_DIN0 + 4) begin
                            din_w[2'(wr_word - A_DIN0)] <=
                                wr_bytes(din_w[2'(wr_word - A_DIN0)], s_axi_wdata, s_axi_wstrb);
                        end else if (wr_word >= A_CTR0 && wr_word < A_CTR0 + 4) begin
                            ctr_w[2'(wr_word - A_CTR0)] <=
                                wr_bytes(ctr_w[2'(wr_word - A_CTR0)], s_axi_wdata, s_axi_wstrb);
                        end
                        // status, dout and the holes: accepted, ignored
                    end
                end

                W_RESP: begin
                    if (s_axi_bready)
                        wstate <= W_IDLE;
                end

                default: wstate <= W_IDLE;
            endcase
        end
    end

    // ---- read channel ----

    typedef enum logic {R_IDLE, R_RESP} rstate_e;
    rstate_e rstate;

    logic       rd_fire;
    logic [4:0] rd_word;
    logic [31:0] rd_data;

    assign rd_fire = (rstate == R_IDLE) && s_axi_arvalid && s_axi_aresetn;
    assign rd_word = s_axi_araddr[6:2];

    assign s_axi_arready = rd_fire;
    assign s_axi_rvalid  = (rstate == R_RESP) && s_axi_aresetn;
    assign s_axi_rresp   = RESP_OKAY;

    always_comb begin
        // unmapped holes, the ctrl pulse bits and the write only key
        // registers all read back 0. KEY0-3 deliberately have no branch here.
        rd_data = 32'h0;
        if (rd_word == A_CTRL)
            rd_data = {29'h0, irq_en, 2'b00};
        else if (rd_word == A_STATUS)
            rd_data = {29'h0, done, busy, key_ready};
        else if (rd_word >= A_DIN0 && rd_word < A_DIN0 + 4)
            rd_data = din_w[2'(rd_word - A_DIN0)];
        else if (rd_word >= A_DOUT0 && rd_word < A_DOUT0 + 4)
            rd_data = dout_r[127 - 32*2'(rd_word - A_DOUT0) -: 32];
        else if (rd_word >= A_CTR0 && rd_word < A_CTR0 + 4)
            rd_data = ctr_w[2'(rd_word - A_CTR0)];
    end

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            rstate      <= R_IDLE;
            s_axi_rdata <= 32'h0;
        end else begin
            case (rstate)
                R_IDLE: begin
                    if (rd_fire) begin
                        s_axi_rdata <= rd_data;   // sample at accept
                        rstate      <= R_RESP;
                    end
                end

                R_RESP: begin
                    if (s_axi_rready)
                        rstate <= R_IDLE;
                end

                default: rstate <= R_IDLE;
            endcase
        end
    end

endmodule
