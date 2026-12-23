// aes_axi_lite testbench. Hand rolled AXI4-Lite BFM rather than the Vivado
// AXI VIP - the VIP drags an IP dependency into the project and this bus is
// small enough that writing the handshakes myself is a better exercise
// anyway. If I have time later I'd like to run the VIP against it too as a
// cross check.
//
// The crypto is already covered by tb_aes_core (all 1000 vectors), so this tb
// is mostly about the wrapper: register readback, byte enables, the ctrl
// pulse bits, the ignore rules (including writes landing while busy), and
// the irq. It runs a smaller batch of vectors through the bus just to prove
// the plumbing end to end.
//
// One BFM detail worth remembering: awready/wready/arready are combinational
// off *valid, so the handshake has to be sampled with the values that were
// on the bus going into the clock edge. That means reading them right after
// @(posedge clk) with no delay - adding a #1 would see the post-edge state
// and miss the handshake entirely.
//
// The BFM drives each channel from its own thread, so a test can put the
// address up before the data or the other way round, and can be slow to
// accept a response. Delays are 0 by default; rand_delays skews every
// transaction. Separately there's a block of protocol assertions that watch
// the bus against the spec rather than against the BFM - see the note on
// them below, they're the answer to "the master and the slave are both mine
// so of course they agree".
//
// gui: set tb_aes_axi_lite as sim top, Run All (not Run Simulation, the
// default 1000ns isn't enough). or from the repo root:
//   xvlog -sv rtl/sbox.sv rtl/subbytes.sv rtl/shiftrows.sv rtl/mixcolumns.sv
//              rtl/key_expand.sv rtl/aes_core.sv rtl/axi/aes_axi_lite.sv
//              tb/tb_aes_axi_lite.sv
//   xelab tb_aes_axi_lite -s tb_aes_axi_lite_sim
//   xsim tb_aes_axi_lite_sim -R

`timescale 1ns / 1ps

module tb_aes_axi_lite;

    localparam int N_RANDOM = 100;   // bump this if I want a longer soak
    // vectors run with randomized skew/stalls. xsim seeds itself the same way
    // every run unless you pass -sv_seed, so a soak failure reproduces as is;
    // xsim tb_aes_axi_lite_sim -R -sv_seed N to shake a different pattern out.
    // ($urandom(seed) itself isn't supported in 2019.2, only $urandom_range.)
    localparam int N_SOAK   = 25;

    // register offsets, same as docs/register_map.md
    localparam logic [6:0] R_CTRL   = 7'h00;
    localparam logic [6:0] R_STATUS = 7'h04;
    localparam logic [6:0] R_KEY0   = 7'h08;
    localparam logic [6:0] R_DIN0   = 7'h18;
    localparam logic [6:0] R_DOUT0  = 7'h28;
    localparam logic [6:0] R_CTR0   = 7'h40;

    localparam int ST_KEY_READY = 0;
    localparam int ST_BUSY      = 1;
    localparam int ST_DONE      = 2;

    logic        clk = 0;
    logic        aresetn;

    logic [6:0]  awaddr;
    logic [2:0]  awprot, arprot;
    logic        awvalid, awready;
    logic [31:0] wdata;
    logic [3:0]  wstrb;
    logic        wvalid, wready;
    logic [1:0]  bresp;
    logic        bvalid, bready;
    logic [6:0]  araddr;
    logic        arvalid, arready;
    logic [31:0] rdata;
    logic [1:0]  rresp;
    logic        rvalid, rready;
    logic        irq;

    int errors = 0, n = 0;

    aes_axi_lite dut (
        .s_axi_aclk    (clk),
        .s_axi_aresetn (aresetn),
        .s_axi_awaddr  (awaddr),
        .s_axi_awprot  (awprot),
        .s_axi_awvalid (awvalid),
        .s_axi_awready (awready),
        .s_axi_wdata   (wdata),
        .s_axi_wstrb   (wstrb),
        .s_axi_wvalid  (wvalid),
        .s_axi_wready  (wready),
        .s_axi_bresp   (bresp),
        .s_axi_bvalid  (bvalid),
        .s_axi_bready  (bready),
        .s_axi_araddr  (araddr),
        .s_axi_arprot  (arprot),
        .s_axi_arvalid (arvalid),
        .s_axi_arready (arready),
        .s_axi_rdata   (rdata),
        .s_axi_rresp   (rresp),
        .s_axi_rvalid  (rvalid),
        .s_axi_rready  (rready),
        .irq           (irq)
    );

    always #5 clk = ~clk;  // 100 MHz

    // ---- protocol checkers ----
    //
    // The BFM and the wrapper were both written by me against the same
    // mental model, so they agree with each other whether or not that model
    // is right. These watch the wires instead and check the handshake rules
    // straight out of the spec (IHI 0022, A3.2 channel handshake): once a
    // VALID goes up it stays up until its READY, and nothing underneath it
    // moves in the meantime. They also police the BFM - if my master ever
    // drops a VALID early or slides an address out from under one, that's
    // caught here rather than silently becoming the thing the wrapper was
    // built to tolerate.

    // slave outputs
    a_bvalid_held: assert property (@(posedge clk) disable iff (!aresetn)
        (bvalid && !bready) |=> bvalid)
        else begin $display("FAIL: BVALID dropped before BREADY"); errors++; end

    a_bresp_stable: assert property (@(posedge clk) disable iff (!aresetn)
        (bvalid && !bready) |=> $stable(bresp))
        else begin $display("FAIL: BRESP moved while BVALID was waiting"); errors++; end

    a_rvalid_held: assert property (@(posedge clk) disable iff (!aresetn)
        (rvalid && !rready) |=> rvalid)
        else begin $display("FAIL: RVALID dropped before RREADY"); errors++; end

    a_rdata_stable: assert property (@(posedge clk) disable iff (!aresetn)
        (rvalid && !rready) |=> $stable(rdata) && $stable(rresp))
        else begin $display("FAIL: RDATA/RRESP moved while RVALID was waiting"); errors++; end

    // master outputs - the BFM policing itself
    a_awvalid_held: assert property (@(posedge clk) disable iff (!aresetn)
        (awvalid && !awready) |=> awvalid && $stable(awaddr) && $stable(awprot))
        else begin $display("FAIL: BFM moved AW before AWREADY"); errors++; end

    a_wvalid_held: assert property (@(posedge clk) disable iff (!aresetn)
        (wvalid && !wready) |=> wvalid && $stable(wdata) && $stable(wstrb))
        else begin $display("FAIL: BFM moved W before WREADY"); errors++; end

    a_arvalid_held: assert property (@(posedge clk) disable iff (!aresetn)
        (arvalid && !arready) |=> arvalid && $stable(araddr) && $stable(arprot))
        else begin $display("FAIL: BFM moved AR before ARREADY"); errors++; end

    // nothing may respond during reset
    a_quiet_in_reset: assert property (@(posedge clk) (!aresetn) |-> (!bvalid && !rvalid))
        else begin $display("FAIL: a response channel was live during reset"); errors++; end

    // and a response can't turn up without a request behind it
    int wr_out = 0, rd_out = 0;
    always_ff @(posedge clk) begin
        if (!aresetn) begin
            wr_out <= 0;
            rd_out <= 0;
        end else begin
            wr_out <= wr_out + ((awvalid && awready) ? 1 : 0) - ((bvalid && bready) ? 1 : 0);
            rd_out <= rd_out + ((arvalid && arready) ? 1 : 0) - ((rvalid && rready) ? 1 : 0);
        end
    end

    a_no_orphan_b: assert property (@(posedge clk) disable iff (!aresetn)
        bvalid |-> (wr_out > 0))
        else begin $display("FAIL: BVALID with no write outstanding"); errors++; end

    a_no_orphan_r: assert property (@(posedge clk) disable iff (!aresetn)
        rvalid |-> (rd_out > 0))
        else begin $display("FAIL: RVALID with no read outstanding"); errors++; end

    // ---- functional coverage ----
    //
    // Mutation testing answers "would the tb notice if the RTL were wrong".
    // This answers the other question, "did the stimulus actually reach the
    // situations the register map talks about": every register region
    // written and read, each byte enable pattern the tests rely on, every
    // CTRL encoding (and CTRL writes landing while busy), all three AW/W
    // orderings, both response channels held off by the master, and the
    // irq in both states. The end of the run prints each group and fails if
    // anything is below 100%, so a test that silently stops reaching a case
    // shows up as a FAIL instead of a quieter green.

    // AW/W ordering going into each write handshake. the wrapper only takes a
    // write once both valids are up, so these record which one waited
    bit aw_alone = 0, w_alone = 0;
    always_ff @(posedge clk) begin
        if (!aresetn || (awvalid && awready)) begin
            aw_alone <= 1'b0;
            w_alone  <= 1'b0;
        end else begin
            if (awvalid && !wvalid) aw_alone <= 1'b1;
            if (wvalid && !awvalid) w_alone  <= 1'b1;
        end
    end

    covergroup cg_write @(posedge clk iff (aresetn && awvalid && awready));
        cp_addr: coverpoint awaddr[6:2] {
            bins ctrl     = {0};
            bins status   = {1};          // read only, must be swallowed
            bins key[]    = {[2:5]};
            bins din[]    = {[6:9]};
            bins dout     = {[10:13]};    // read only, must be swallowed
            bins ctr[]    = {[16:19]};
            bins unmapped = {[14:15], [20:31]};
        }
        cp_strb: coverpoint wstrb {
            bins full      = {4'b1111};
            bins low_half  = {4'b0011};
            bins high_half = {4'b1100};
        }
        cp_order: coverpoint {aw_alone, w_alone} {
            bins same_cycle = {2'b00};
            bins aw_first   = {2'b10};
            bins w_first    = {2'b01};
        }
    endgroup

    covergroup cg_ctrl @(posedge clk iff (aresetn && awvalid && awready && awaddr[6:2] == 0));
        cp_bits: coverpoint wdata[4:0] {
            bins clear    = {5'b00000};
            bins key_load = {5'b00001};
            bins start_only = {5'b00010};
            bins both     = {5'b00011};     // KEY_LOAD has to win
            bins irq_en   = {5'b00100};
            bins wipe     = {5'b01000};
            bins wipe_all = {5'b01011};     // KEY_WIPE has to win
            bins ctr_start = {5'b10010};
            bins ctr_only = {5'b10000};     // CTR without START does nothing
            bins ctr_both = {5'b10011};     // KEY_LOAD wins, no block runs
        }
        cp_ctr: coverpoint {wdata[4] & wdata[1] & wstrb[0], dut.busy} {
            bins idle = {2'b10};
            bins busy = {2'b11};          // ignored, the counter can't move
        }
        cp_wipe: coverpoint {wdata[3] & wstrb[0], dut.busy} {
            bins idle = {2'b10};
            bins busy = {2'b11};          // the one bit that isn't ignored
        }
        cp_busy: coverpoint dut.busy {
            bins idle = {1'b0};
            bins busy = {1'b1};           // must be ignored
        }
        cp_byte0: coverpoint wstrb[0] {
            bins on  = {1'b1};
            bins off = {1'b0};            // must be ignored too
        }
    endgroup

    covergroup cg_read @(posedge clk iff (aresetn && arvalid && arready));
        cp_addr: coverpoint araddr[6:2] {
            bins ctrl     = {0};
            bins status   = {1};
            bins key[]    = {[2:5]};      // write only, must read 0
            bins din[]    = {[6:9]};
            bins dout[]   = {[10:13]};
            bins ctr[]    = {[16:19]};
            bins unmapped = {[14:15], [20:31]};
        }
    endgroup

    covergroup cg_resp @(posedge clk iff aresetn);
        cp_b_held: coverpoint (bvalid && !bready) { bins held = {1'b1}; }
        cp_r_held: coverpoint (rvalid && !rready) { bins held = {1'b1}; }
        cp_irq:    coverpoint irq { bins low = {1'b0}; bins high = {1'b1}; }
    endgroup

    cg_write cov_write = new();
    cg_ctrl  cov_ctrl  = new();
    cg_read  cov_read  = new();
    cg_resp  cov_resp  = new();

    task automatic check_coverage;
        real c [4];
        string name [4] = '{"writes", "ctrl", "reads", "responses"};
        c[0] = cov_write.get_coverage();
        c[1] = cov_ctrl.get_coverage();
        c[2] = cov_read.get_coverage();
        c[3] = cov_resp.get_coverage();
        for (int i = 0; i < 4; i++) begin
            if (c[i] < 100.0) begin
                $display("FAIL: functional coverage, %s at %0.1f%%", name[i], c[i]);
                errors++;
            end else begin
                $display("PASS: functional coverage, %s at 100%%", name[i]);
            end
        end
    endtask

    // ---- BFM ----

    // Each channel gets its own thread so they can be driven out of step -
    // address before data, data before address, a master that dawdles before
    // accepting its response. The delays are module level and default to 0,
    // so every directed test below drives the bus exactly the way it did
    // before; set rand_delays and the BFM skews every transaction instead.
    int dly_aw = 0, dly_w = 0, dly_b = 0, dly_ar = 0, dly_r = 0;
    bit rand_delays = 0;

    task automatic pick_delays;
        if (rand_delays) begin
            dly_aw = $urandom_range(0, 4);
            dly_w  = $urandom_range(0, 4);
            dly_b  = $urandom_range(0, 4);
            dly_ar = $urandom_range(0, 4);
            dly_r  = $urandom_range(0, 4);
        end
    endtask

    task automatic axi_write(input logic [6:0] addr,
                             input logic [31:0] data,
                             input logic [3:0]  strb = 4'hf);
        pick_delays();
        fork
            begin : aw_ch
                @(posedge clk);
                repeat (dly_aw) @(posedge clk);
                awaddr  <= addr;
                awprot  <= 3'b010;   // nonsecure data access - value is
                                     // ignored, but drive something non-zero
                                     // so a wrapper that accidentally decoded
                                     // it would misbehave
                awvalid <= 1'b1;
                forever begin
                    @(posedge clk);
                    if (awready) break;   // no delay here, see the note up top
                end
                awvalid <= 1'b0;
            end
            begin : w_ch
                @(posedge clk);
                repeat (dly_w) @(posedge clk);
                wdata  <= data;
                wstrb  <= strb;
                wvalid <= 1'b1;
                forever begin
                    @(posedge clk);
                    if (wready) break;
                end
                wvalid <= 1'b0;
            end
            begin : b_ch
                @(posedge clk);
                repeat (dly_b) @(posedge clk);
                bready <= 1'b1;
                forever begin
                    @(posedge clk);
                    if (bvalid && bready) break;
                end
                if (bresp !== 2'b00) begin
                    $display("FAIL: write to 0x%02x got bresp %b", addr, bresp);
                    errors++;
                end
                bready <= 1'b0;
            end
        join
    endtask

    task automatic axi_read(input logic [6:0] addr, output logic [31:0] data);
        pick_delays();
        fork
            begin : ar_ch
                @(posedge clk);
                repeat (dly_ar) @(posedge clk);
                araddr  <= addr;
                arprot  <= 3'b010;
                arvalid <= 1'b1;
                forever begin
                    @(posedge clk);
                    if (arready) break;
                end
                arvalid <= 1'b0;
            end
            begin : r_ch
                @(posedge clk);
                repeat (dly_r) @(posedge clk);
                rready <= 1'b1;
                forever begin
                    @(posedge clk);
                    if (rvalid && rready) begin
                        data = rdata;
                        break;
                    end
                end
                if (rresp !== 2'b00) begin
                    $display("FAIL: read from 0x%02x got rresp %b", addr, rresp);
                    errors++;
                end
                rready <= 1'b0;
            end
        join
    endtask

    task automatic check_reg(input logic [6:0] addr,
                             input logic [31:0] exp,
                             input string what);
        logic [31:0] got;
        axi_read(addr, got);
        if (got !== exp) begin
            $display("FAIL: %s (0x%02x) = %08x, expected %08x", what, addr, got, exp);
            errors++;
        end
    endtask

    // ---- helpers that speak the register map ----

    task automatic write_key(input logic [127:0] k);
        for (int i = 0; i < 4; i++)
            axi_write(R_KEY0 + 7'(4*i), k[127 - 32*i -: 32]);
    endtask

    task automatic write_din(input logic [127:0] pt);
        for (int i = 0; i < 4; i++)
            axi_write(R_DIN0 + 7'(4*i), pt[127 - 32*i -: 32]);
    endtask

    task automatic read_dout(output logic [127:0] ct);
        logic [31:0] w;
        for (int i = 0; i < 4; i++) begin
            axi_read(R_DOUT0 + 7'(4*i), w);
            ct[127 - 32*i -: 32] = w;
        end
    endtask

    task automatic poll_status(input int bitnum);
        logic [31:0] s;
        forever begin
            axi_read(R_STATUS, s);
            if (s[bitnum]) break;
        end
    endtask

    // KEY_LOAD on whatever KEY0-3 hold right now, without writing them
    task automatic load_key_regs;
        axi_write(R_CTRL, 32'h1);        // KEY_LOAD
        poll_status(ST_KEY_READY);
    endtask

    task automatic load_key(input logic [127:0] k);
        write_key(k);
        load_key_regs();
    endtask

    task automatic encrypt(input logic [127:0] pt, input logic [127:0] exp_ct);
        logic [127:0] ct;
        write_din(pt);
        axi_write(R_CTRL, 32'h2);        // START
        poll_status(ST_DONE);
        read_dout(ct);
        if (ct !== exp_ct) begin
            $display("FAIL: pt=%032x -> %032x, expected %032x", pt, ct, exp_ct);
            errors++;
        end
        n++;
    endtask

    // ---- CTR mode ----

    task automatic write_ctr(input logic [127:0] c);
        for (int i = 0; i < 4; i++)
            axi_write(R_CTR0 + 7'(4*i), c[127 - 32*i -: 32]);
    endtask

    task automatic check_ctr(input logic [127:0] exp, input string what);
        for (int i = 0; i < 4; i++)
            check_reg(R_CTR0 + 7'(4*i), exp[127 - 32*i -: 32], {"CTR ", what});
    endtask

    // one block in CTR mode with whatever is in the counter
    task automatic ctr_block(input logic [127:0] din, input logic [127:0] exp,
                             input string what);
        logic [127:0] got;
        write_din(din);
        axi_write(R_CTRL, 32'h12);       // START and CTR
        poll_status(ST_DONE);
        read_dout(got);
        if (got !== exp) begin
            $display("FAIL: %s din=%032x -> %032x, expected %032x", what, din, got, exp);
            errors++;
        end
        n++;
    endtask

    // everything KEY_WIPE promises to clear. the key can't be read over the bus,
    // so this has to look at the flops themselves
    task automatic check_wiped(input string what);
        logic [127:0] ct;
        if ({dut.key_w[0], dut.key_w[1], dut.key_w[2], dut.key_w[3]} !== 128'h0 ||
            dut.u_aes_core.u_key_expand.round_keys !== 1408'h0 ||
            dut.u_aes_core.u_key_expand.prev !== 128'h0 ||
            dut.u_aes_core.state_reg !== 128'h0 ||
            dut.xor_r !== 128'h0) begin
            $display("FAIL: %s left something behind", what);
            errors++;
        end
        check_reg(R_STATUS, 32'h0, {"STATUS after ", what});
        for (int i = 0; i < 4; i++)
            check_reg(R_DIN0 + 7'(4*i), 32'h0, {"DIN after ", what});
        check_ctr(128'h0, {"after ", what});
        read_dout(ct);
        if (ct !== 128'h0) begin
            $display("FAIL: DOUT after %s = %032x, expected 0", what, ct);
            errors++;
        end
    endtask

    // ---- vector file ----

    function automatic int open_vec(input string name);
        int fd;
        fd = $fopen({"vectors/", name}, "r");
        if (fd == 0) fd = $fopen(name, "r");
        if (fd == 0) begin
            $display("FAIL: can't open %s", name);
            $finish;
        end
        return fd;
    endfunction

    logic [127:0] vk, vpt, vct, rb;
    logic [127:0] reuse_pt [0:2], reuse_ct [0:2];
    logic [127:0] vctr, c_ctr [0:3], c_in [0:3], c_out [0:3];
    logic [31:0]  d;
    int fd, nline, e0, first;
    longint t0;

    // watchdog - a hang (dead handshake, done that never comes) used to just
    // spin forever, which in a scripted run looks the same as still working
    initial begin
        #2ms;
        $display("FAIL: watchdog timeout, something hung");
        $finish;   // not $fatal - xsim -R stops at a prompt on $fatal
    end

    initial begin
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awaddr  = 0; wdata  = 0; wstrb  = 4'hf; araddr = 0;
        awprot  = 0; arprot = 0;
        aresetn = 0;
        repeat (4) @(posedge clk);
        aresetn <= 1'b1;
        repeat (2) @(posedge clk);

        // +wave saves a short run in wave.vcd and stops, that's what
        // scripts/plot_wave.py draws: the FIPS-197 block twice in a row, then
        // once more with a KEY_WIPE in the middle of it
        if ($test$plusargs("wave")) begin
            $dumpfile("wave.vcd");
            $dumpvars(0, dut);
            load_key(128'h2b7e151628aed2a6abf7158809cf4f3c);
            repeat (2)
                encrypt(128'h3243f6a8885a308d313198a2e0370734,
                        128'h3925841d02dc09fbdc118597196a0b32);
            write_din(128'h3243f6a8885a308d313198a2e0370734);
            axi_write(R_CTRL, 32'h2);
            axi_write(R_CTRL, 32'h8);
            repeat (5) @(posedge clk);
            $display("saved wave.vcd, %0d errors", errors);
            $finish;
        end

        // 1. everything should come out of reset zeroed. DOUT is in this list
        //    now - it used to be wired straight to the core's state register,
        //    so before the first block it read X and this check would have
        //    failed (which is why it wasn't here)
        check_reg(R_CTRL,   32'h0, "CTRL at reset");
        check_reg(R_STATUS, 32'h0, "STATUS at reset");
        check_reg(R_KEY0,   32'h0, "KEY0 at reset");
        check_reg(R_DIN0,   32'h0, "DIN0 at reset");
        check_ctr(128'h0, "at reset");
        read_dout(rb);
        if (rb !== 128'h0) begin
            $display("FAIL: DOUT at reset = %032x, expected 0", rb);
            errors++;
        end

        // 2. plain register readback, and the key registers are write only:
        //    a key that was written has to read back as 0, every word
        axi_write(R_DIN0 + 7'h8, 32'h01234567);
        check_reg(R_DIN0 + 7'h8, 32'h01234567, "DIN2 readback");
        write_key(128'h2b7e151628aed2a6abf7158809cf4f3c);
        for (int i = 0; i < 4; i++)
            check_reg(R_KEY0 + 7'(4*i), 32'h0, "KEY word read (write only)");

        // 3. byte enables. the key can't be read back any more, so the proof
        //    that only the strobed bytes moved is the ciphertext: build KEY1
        //    out of two partial writes over a junk value, with ff filler in
        //    the unstrobed lanes. a wrapper that ignored wstrb would end up
        //    with ff bytes in the key, one that inverted it would keep the
        //    junk, and either way the KAT after step 4 fails. no KEY_LOAD
        //    yet - step 4 needs the core to still have no key.
        axi_write(R_KEY0 + 7'h4, 32'hdeadbeef);
        axi_write(R_KEY0 + 7'h4, 32'h28aeffff, 4'b1100);
        axi_write(R_KEY0 + 7'h4, 32'hffffd2a6, 4'b0011);

        // 4. START before a key is loaded should be dropped on the floor
        axi_write(R_CTRL, 32'h2);
        repeat (4) @(posedge clk);
        check_reg(R_STATUS, 32'h0, "STATUS after START with no key");

        // 4b. now expand the key step 3 assembled and run the FIPS-197 block
        e0 = errors;
        load_key_regs();
        write_din(128'h3243f6a8885a308d313198a2e0370734);
        axi_write(R_CTRL, 32'h2);
        poll_status(ST_DONE);
        read_dout(rb);
        if (rb !== 128'h3925841d02dc09fbdc118597196a0b32) begin
            $display("FAIL: key built from partial writes encrypts to %032x", rb);
            errors++;
        end
        if (errors == e0)
            $display("PASS: KEY regs write only, byte enables land in the key");

        // 4c. a CTRL write with the bottom byte not enabled has to do nothing.
        //     every bit is set in it, so a wrapper that forgot to check
        //     wstrb[0] wipes the key and turns IRQ_EN on. then again without
        //     the wipe bit, where it would expand the key again (KEY_READY
        //     drops and stays down longer than the read takes)
        e0 = errors;
        axi_write(R_CTRL, 32'hf, 4'b1110);
        check_reg(R_STATUS, 32'h5, "STATUS after CTRL write without byte 0");
        axi_write(R_CTRL, 32'h7, 4'b1110);
        check_reg(R_STATUS, 32'h5, "STATUS after CTRL write without byte 0");
        check_reg(R_CTRL, 32'h0, "IRQ_EN after CTRL write without byte 0");
        if (errors == e0)
            $display("PASS: CTRL write without byte 0 is ignored");

        // 4d. reset before step 5. step 4b just ran a block, so DONE is high
        //     and stays high until the next START (KEY_LOAD doesn't clear
        //     it) - step 5 uses "DONE never came up" as its proof that START
        //     was dropped, so it needs DONE low going in
        aresetn <= 1'b0;
        repeat (3) @(posedge clk);
        aresetn <= 1'b1;
        repeat (2) @(posedge clk);

        // 5. writing both KEY_LOAD and START at once - key_load has to win.
        //    take two on this test. take one waited and looked at the settled
        //    levels, but KEY_READY was still high from the load above, so
        //    "key_load won" and "the write did nothing at all" read identical
        //    afterwards - a mutation that dropped both bits passed. the tell
        //    is the transient: if key_load really fired, then right after the
        //    write the core is busy re-expanding with KEY_READY down. a read
        //    lands ~3 cycles after the write and the expansion takes 11, so
        //    the window is comfortably visible.
        write_key(128'h2b7e151628aed2a6abf7158809cf4f3c);
        axi_write(R_CTRL, 32'h1);
        poll_status(ST_KEY_READY);
        e0 = errors;
        axi_write(R_CTRL, 32'h3);
        axi_read(R_STATUS, d);           // lands inside the expansion window
        if (d[ST_BUSY] !== 1'b1 || d[ST_KEY_READY] !== 1'b0) begin
            $display("FAIL: CTRL=3 didn't kick off a re-expansion (busy=%b key_ready=%b)",
                     d[ST_BUSY], d[ST_KEY_READY]);
            errors++;
        end
        poll_status(ST_KEY_READY);       // let the expansion finish
        axi_read(R_STATUS, d);
        if (d[ST_DONE] !== 1'b0) begin
            $display("FAIL: START ran when KEY_LOAD was set too, DONE came up");
            errors++;
        end
        if (errors == e0)
            $display("PASS: KEY_LOAD wins when both ctrl bits are set");

        // 6. the FIPS-197 known answer vector, all the way through the bus
        fd = open_vec("fips197_kat.txt");
        if ($fscanf(fd, "%h %h %h", vk, vpt, vct) != 3) begin
            $display("FAIL: bad fips197_kat.txt");
            $finish;
        end
        $fclose(fd);
        load_key(vk);
        encrypt(vpt, vct);
        if (errors == 0)
            $display("PASS: FIPS-197 KAT over AXI");

        // 7. read only and unmapped addresses. bresp is hardwired OKAY, so
        //    just writing and checking the response proves nothing (a mutation
        //    that routed DOUT writes into the key regs passed take one of this
        //    test) - the write has to be shown to land *nowhere*, so read the
        //    likely victims back afterwards
        axi_write(R_STATUS, 32'hffffffff);       // should be swallowed
        axi_read(R_STATUS, d);
        if (d[31:3] !== 29'h0) begin
            $display("FAIL: STATUS took a write, reads %08x", d);
            errors++;
        end
        axi_write(R_DOUT0, 32'hffffffff);        // read only, also swallowed
        read_dout(rb);
        if (rb !== vct) begin
            $display("FAIL: DOUT changed after a write to it: %032x", rb);
            errors++;
        end
        // the key can't be read back, so re-expand whatever is sitting in
        // KEY0-3 and rerun the KAT - if a swallowed write had landed in the
        // key the ciphertext changes
        load_key_regs();
        encrypt(vpt, vct);
        axi_write(7'h38, 32'hffffffff);          // unmapped, swallowed too
        check_reg(7'h38, 32'h0, "unmapped 0x38");
        check_reg(7'h3c, 32'h0, "unmapped 0x3c");
        axi_write(7'h50, 32'hffffffff);
        check_reg(7'h50, 32'h0, "unmapped 0x50");
        check_ctr(128'h0, "after unmapped writes");

        // 8. irq follows DONE once it's enabled
        if (irq !== 1'b0) begin
            $display("FAIL: irq high with IRQ_EN clear");
            errors++;
        end
        axi_write(R_CTRL, 32'h4);                // IRQ_EN
        check_reg(R_CTRL, 32'h4, "CTRL readback (pulse bits read 0)");
        #1;
        if (irq !== 1'b1) begin                  // DONE is still set from step 6
            $display("FAIL: irq didn't follow DONE");
            errors++;
        end
        axi_write(R_CTRL, 32'h0);                // clear IRQ_EN
        #1;
        if (irq !== 1'b0) begin
            $display("FAIL: irq stuck after clearing IRQ_EN");
            errors++;
        end else begin
            $display("PASS: irq tracks DONE & IRQ_EN");
        end

        // 9. a batch of real vectors through the bus
        fd    = open_vec("random_1000.txt");
        nline = 0;
        while (nline < N_RANDOM && $fscanf(fd, "%h %h %h", vk, vpt, vct) == 3) begin
            if (nline < 3) begin
                reuse_pt[nline] = vpt;
                reuse_ct[nline] = vct;
            end
            nline++;
            load_key(vk);
            encrypt(vpt, vct);
        end
        $fclose(fd);
        $display("ran %0d vectors over AXI", nline);

        // 10. one key load, several blocks - the case the wrapper exists for
        load_key(128'h0);
        for (int i = 0; i < 3; i++) begin
            encrypt(reuse_pt[i], reuse_ct[i]);
            axi_read(R_STATUS, d);
            if (!d[ST_KEY_READY]) begin
                $display("FAIL: KEY_READY dropped after block %0d", i);
                errors++;
            end
        end

        // 10b. how long a block really takes over the bus: 4 DIN writes, the
        //      START write, polling DONE, 4 DOUT reads, one at a time. this
        //      is the readme's bus throughput number (the core alone is 11)
        t0 = $time;
        for (int i = 0; i < 30; i++)
            encrypt(reuse_pt[i % 3], reuse_ct[i % 3]);
        $display("bus throughput: %0d clocks per block, one transaction at a time",
                 ($time - t0) / 10 / 30);

        // 11. START while busy is dropped. the register map promises this and
        //     nothing tested it - no CTRL write ever landed while the core
        //     was running. kick off a block, hit START again mid encryption,
        //     and make sure exactly one block ran. (the wrapper's !busy gate
        //     and the core fsm enforce this identically, so this checks the
        //     contract, not which of the two layers did it.)
        e0 = errors;
        write_din(reuse_pt[0]);
        axi_write(R_CTRL, 32'h2);        // start the block
        axi_write(R_CTRL, 32'h2);        // lands a few cycles in - dropped
        axi_read(R_STATUS, d);
        if (d[ST_BUSY] !== 1'b1) begin
            $display("FAIL: expected to land in the busy window (STATUS=%08x)", d);
            errors++;
        end
        poll_status(ST_DONE);
        read_dout(rb);
        if (rb !== reuse_ct[0]) begin
            $display("FAIL: START while busy corrupted the block: %032x", rb);
            errors++;
        end
        // wait out a whole extra block time - if the second START had been
        // latched somewhere it would rerun and DONE would blink
        repeat (16) @(posedge clk);
        axi_read(R_STATUS, d);
        if (d[ST_DONE] !== 1'b1 || d[ST_BUSY] !== 1'b0) begin
            $display("FAIL: something ran after the dropped START (STATUS=%08x)", d);
            errors++;
        end
        if (errors == e0)
            $display("PASS: START while busy is dropped");

        // 12. KEY_LOAD while busy is dropped too - the key has to survive
        e0 = errors;
        write_din(reuse_pt[1]);
        axi_write(R_CTRL, 32'h2);
        axi_write(R_CTRL, 32'h1);        // key_load mid encryption - dropped
        poll_status(ST_DONE);
        read_dout(rb);
        if (rb !== reuse_ct[1]) begin
            $display("FAIL: KEY_LOAD while busy corrupted the block: %032x", rb);
            errors++;
        end
        axi_read(R_STATUS, d);
        if (d[ST_KEY_READY] !== 1'b1) begin
            $display("FAIL: KEY_LOAD while busy killed the loaded key");
            errors++;
        end
        encrypt(reuse_pt[2], reuse_ct[2]);   // and the key still works
        if (errors == e0)
            $display("PASS: KEY_LOAD while busy is dropped");

        // 13. DOUT holds the last finished block while a new one is running.
        //     ciphertext used to come straight off the core's state register,
        //     so a read landing mid encryption handed the bus a partially
        //     encrypted block. now it's captured on the done edge.
        e0 = errors;
        write_din(reuse_pt[0]);
        axi_write(R_CTRL, 32'h2);
        axi_read(R_STATUS, d);           // land inside the encryption
        if (d[ST_BUSY] !== 1'b1) begin
            $display("FAIL: expected to be mid encryption (STATUS=%08x)", d);
            errors++;
        end
        //  one word, not all four: a bus read is ~3-4 cycles and the block
        //  only takes 11, so read_dout() here would still be reading when the
        //  encryption finished and would splice the old and new ciphertexts
        //  together. that's the torn read hazard the register map warns about
        //  - worth knowing that it is easy to hit by accident. one word lands
        //  ~5 cycles before the capture, which is the margin this check wants.
        axi_read(R_DOUT0, d);
        if (d !== reuse_ct[2][127:96]) begin
            $display("FAIL: DOUT0 moved mid encryption: %08x (want the previous block %08x)",
                     d, reuse_ct[2][127:96]);
            errors++;
        end
        poll_status(ST_DONE);
        read_dout(rb);
        if (rb !== reuse_ct[0]) begin
            $display("FAIL: DOUT didn't update after done: %032x", rb);
            errors++;
        end
        if (errors == e0)
            $display("PASS: DOUT holds the last block, no mid round state on the bus");

        // 14. DOUT is valid as soon as DONE reads back set - the capture is a
        //     cycle behind the core's done, so check software can't outrun it
        e0 = errors;
        write_din(reuse_pt[1]);
        axi_write(R_CTRL, 32'h2);
        poll_status(ST_DONE);            // returns the instant DONE reads 1
        axi_read(R_DOUT0, d);            // very next transaction
        if (d !== reuse_ct[1][127:96]) begin
            $display("FAIL: DOUT0 stale right after DONE: %08x, expected %08x",
                     d, reuse_ct[1][127:96]);
            errors++;
        end
        if (errors == e0)
            $display("PASS: DOUT valid on the first read after DONE");

        // 15. reset while a response is pending. bvalid has to drop straight
        //     away, not linger until the next clock edge, and the wrapper has
        //     to come back usable afterwards
        e0 = errors;
        @(posedge clk);
        awaddr <= R_KEY0; wdata <= 32'hcafef00d; wstrb <= 4'hf;
        awvalid <= 1'b1; wvalid <= 1'b1; bready <= 1'b0;   // hold the response
        forever begin
            @(posedge clk);
            if (awready && wready) break;
        end
        awvalid <= 1'b0; wvalid <= 1'b0;
        forever begin
            @(posedge clk);
            if (bvalid) break;
        end
        aresetn <= 1'b0;                 // reset with BVALID still up
        #1;
        if (bvalid !== 1'b0) begin
            $display("FAIL: BVALID stayed high while ARESETN was low");
            errors++;
        end
        repeat (3) @(posedge clk);
        aresetn <= 1'b1;
        repeat (2) @(posedge clk);
        bready <= 1'b0;
        check_reg(R_STATUS, 32'h0, "STATUS after reset");
        // KEY0 had cafef00d written just before the reset. it reads 0 no
        // matter what now, so show the reset cleared it by expanding the
        // registers as they stand and checking against an all zero key
        // vector (the first lines of random_1000.txt use key 0)
        load_key_regs();
        encrypt(reuse_pt[0], reuse_ct[0]);
        if (errors == e0)
            $display("PASS: reset drops a pending response and clears the regs");

        // 16. reset in the middle of an encryption. the core has to come back
        //     idle rather than finishing the block or wedging
        e0 = errors;
        load_key(128'h0);
        write_din(reuse_pt[0]);
        axi_write(R_CTRL, 32'h2);
        axi_read(R_STATUS, d);
        if (d[ST_BUSY] !== 1'b1) begin
            $display("FAIL: expected busy before the mid encryption reset");
            errors++;
        end
        aresetn <= 1'b0;
        repeat (3) @(posedge clk);
        aresetn <= 1'b1;
        repeat (2) @(posedge clk);
        axi_read(R_STATUS, d);
        if (d !== 32'h0) begin
            $display("FAIL: STATUS after mid encryption reset = %08x, expected 0", d);
            errors++;
        end
        // and it still works afterwards
        load_key(128'h0);
        encrypt(reuse_pt[0], reuse_ct[0]);
        if (errors == e0)
            $display("PASS: reset mid encryption recovers");

        // 17. channel skew and response stalls, directed. the BFM used to
        //     put AWVALID and WVALID up in the same cycle every single time
        //     and pre-assert BREADY/RREADY, so none of this was reachable:
        //     the wrapper waits for both valids before it takes anything, and
        //     it has to hold a response until the master is ready for it.
        //     the protocol checkers above are what actually watch the hold
        //     behaviour - these just create the situations.
        e0 = errors;
        load_key(128'h2b7e151628aed2a6abf7158809cf4f3c);

        dly_aw = 5; dly_w = 0; dly_b = 0;            // data well before address
        axi_write(R_DIN0, 32'h3243f6a8);
        dly_aw = 0; dly_w = 5;                       // address well before data
        axi_write(R_DIN0 + 7'h4, 32'h885a308d);
        dly_w = 0; dly_b = 6;                        // slow to take the response
        axi_write(R_DIN0 + 7'h8, 32'h313198a2);
        dly_b = 0;
        axi_write(R_DIN0 + 7'hc, 32'he0370734);

        dly_ar = 4; dly_r = 0;                       // late address on a read
        check_reg(R_DIN0, 32'h3243f6a8, "DIN0 after skewed writes");
        dly_ar = 0; dly_r = 6;                       // slow to take read data
        check_reg(R_DIN0 + 7'h4, 32'h885a308d, "DIN1 after skewed writes");
        dly_r = 0;
        check_reg(R_DIN0 + 7'h8, 32'h313198a2, "DIN2 after skewed writes");
        check_reg(R_DIN0 + 7'hc, 32'he0370734, "DIN3 after skewed writes");

        // and the block those skewed writes assembled still encrypts right
        axi_write(R_CTRL, 32'h2);
        poll_status(ST_DONE);
        read_dout(rb);
        if (rb !== 128'h3925841d02dc09fbdc118597196a0b32) begin
            $display("FAIL: KAT through skewed transfers gave %032x", rb);
            errors++;
        end
        if (errors == e0)
            $display("PASS: channel skew and response stalls");

        // 18. soak with every transaction randomly skewed and stalled,
        //     status polls and DOUT reads included
        e0 = errors;
        rand_delays = 1;
        fd    = open_vec("random_1000.txt");
        nline = 0;
        while (nline < N_SOAK && $fscanf(fd, "%h %h %h", vk, vpt, vct) == 3) begin
            nline++;
            load_key(vk);
            encrypt(vpt, vct);
        end
        $fclose(fd);
        rand_delays = 0;
        // or the last random ones stick around for the tests after this
        dly_aw = 0; dly_w = 0; dly_b = 0; dly_ar = 0; dly_r = 0;
        if (errors == e0)
            $display("PASS: %0d vectors with randomized skew/stalls", nline);

        // 19. KEY_WIPE. first with nothing going on, then landing at different
        //     points of an expansion and an encryption, some of them with
        //     KEY_LOAD and START set in the same write (the wipe has to win).
        //     tb_aes_core does it on every single cycle, this is about the
        //     wrapper
        e0 = errors;
        load_key(vk);
        encrypt(vpt, vct);
        axi_write(R_CTRL, 32'h8);
        @(posedge clk);          // the flops clear on the same edge the response is taken
        check_wiped("a wipe");
        for (int i = 0; i < 24; i++) begin
            load_key(vk);
            encrypt(vpt, vct);                       // so DOUT holds something
            write_ctr({4{32'hc0c0c0c0}});
            axi_write(R_CTRL, i < 12 ? 32'h1 : 32'h12);
            repeat (i % 12) @(posedge clk);
            axi_write(R_CTRL, i[0] ? 32'hb : 32'h8);
            repeat (20) @(posedge clk);              // anything still running would finish
            check_wiped($sformatf("wipe number %0d", i));
        end
        // no key any more, so START does nothing
        axi_write(R_CTRL, 32'h2);
        repeat (20) @(posedge clk);
        check_reg(R_STATUS, 32'h0, "STATUS after START on a wiped key");
        // and it takes a new key like nothing happened
        load_key(vk);
        encrypt(vpt, vct);
        if (errors == e0)
            $display("PASS: KEY_WIPE leaves nothing behind, idle or busy");

        // 20. CTR mode, every message in ctr.txt. the first ones are NIST's and
        //     the RFC's own examples and one of them wraps the counter. the
        //     counter only gets written at the start of a message, so from the
        //     second block on this only works if it counts by itself
        e0    = errors;
        nline = 0;
        fd    = open_vec("ctr.txt");
        while ($fscanf(fd, "%d %h %h %h %h", first, vk, vctr, vpt, vct) == 5) begin
            if (nline < 4) begin         // the NIST example, for the tests below
                c_ctr[nline] = vctr;
                c_in[nline]  = vpt;
                c_out[nline] = vct;
            end
            if (first == 1) begin
                load_key(vk);
                write_ctr(vctr);
            end
            ctr_block(vpt, vct, "CTR");
            check_ctr({vctr[127:32], vctr[31:0] + 32'd1}, "after a block");
            nline++;
        end
        $fclose(fd);
        if (nline < 100) begin
            $display("FAIL: only got %0d blocks out of ctr.txt", nline);
            errors++;
        end
        if (errors == e0)
            $display("PASS: %0d CTR blocks, counter moves on by itself", nline);

        // 21. decrypt. same key, same counter, ciphertext in, plaintext out
        e0 = errors;
        load_key(128'h2b7e151628aed2a6abf7158809cf4f3c);
        write_ctr(c_ctr[0]);
        for (int i = 0; i < 4; i++)
            ctr_block(c_out[i], c_in[i], "CTR decrypt");
        if (errors == e0)
            $display("PASS: CTR mode decrypts its own output");

        // 22. everything that must not move the counter. a skipped count would
        //     make the rest of the message come out as garbage on the other end
        e0 = errors;
        write_ctr(c_ctr[1]);
        axi_write(R_CTRL, 32'h10);               // CTR without START
        axi_write(R_CTRL, 32'h12, 4'b1110);      // byte 0 not enabled
        repeat (16) @(posedge clk);
        check_ctr(c_ctr[1], "after CTR without a START");
        encrypt(128'h3243f6a8885a308d313198a2e0370734,
                128'h3925841d02dc09fbdc118597196a0b32);   // a normal block
        check_ctr(c_ctr[1], "after a normal block");
        axi_write(R_CTRL, 32'h13);               // KEY_LOAD wins, so no block
        poll_status(ST_KEY_READY);
        repeat (16) @(posedge clk);
        check_ctr(c_ctr[1], "after KEY_LOAD, START and CTR together");
        write_din(c_in[1]);
        axi_write(R_CTRL, 32'h12);
        axi_write(R_CTRL, 32'h12);               // lands mid block - dropped
        axi_read(R_STATUS, d);
        if (d[ST_BUSY] !== 1'b1) begin
            $display("FAIL: expected to be mid block (STATUS=%08x)", d);
            errors++;
        end
        poll_status(ST_DONE);
        repeat (16) @(posedge clk);
        check_ctr(c_ctr[2], "after a START while busy");
        read_dout(rb);
        if (rb !== c_out[1]) begin
            $display("FAIL: START while busy broke the CTR block: %032x", rb);
            errors++;
        end
        if (errors == e0)
            $display("PASS: only a CTR block that really runs moves the counter");

        // 23. DIN and the counter can both be written for the next block while
        //     this one is still running. and a normal START mid block, which is
        //     dropped, can't turn the running block into a normal one
        e0 = errors;
        write_ctr(c_ctr[2]);
        write_din(c_in[2]);
        axi_write(R_CTRL, 32'h12);
        axi_write(R_CTRL, 32'h2);
        axi_write(R_DIN0, 32'hffffffff);
        axi_write(R_CTR0, 32'hffffffff);
        if (dut.busy !== 1'b1) begin             // no time left for a STATUS read
            $display("FAIL: those writes missed the block");
            errors++;
        end
        poll_status(ST_DONE);
        read_dout(rb);
        if (rb !== c_out[2]) begin
            $display("FAIL: writing DIN and CTR mid block changed it: %032x", rb);
            errors++;
        end
        // byte enables, build the counter back up out of halves
        axi_write(R_CTR0, {c_ctr[3][127:112], 16'haaaa}, 4'b1100);
        axi_write(R_CTR0, {16'haaaa, c_ctr[3][111:96]},  4'b0011);
        ctr_block(c_in[3], c_out[3], "CTR after partial writes");
        // and going back to normal doesn't xor anything in
        encrypt(128'h3243f6a8885a308d313198a2e0370734,
                128'h3925841d02dc09fbdc118597196a0b32);
        if (errors == e0)
            $display("PASS: a CTR block can't be changed once it's running");

        // 24. a dropped START with no key, and a reset, for the counter this time
        e0 = errors;
        axi_write(R_CTRL, 32'h8);
        write_ctr(c_ctr[0]);
        axi_write(R_CTRL, 32'h12);
        repeat (16) @(posedge clk);
        check_ctr(c_ctr[0], "after START with no key");
        load_key(128'h2b7e151628aed2a6abf7158809cf4f3c);
        ctr_block(c_in[0], c_out[0], "CTR before a reset");
        aresetn <= 1'b0;
        repeat (3) @(posedge clk);
        aresetn <= 1'b1;
        repeat (2) @(posedge clk);
        check_wiped("a reset");
        if (errors == e0)
            $display("PASS: no key means no count, and reset clears the counter");

        check_coverage();

        if (errors == 0)
            $display("PASS: aes_axi_lite, %0d blocks through the bus", n);
        else
            $display("FAIL: %0d errors", errors);
        $finish;
    end

endmodule
