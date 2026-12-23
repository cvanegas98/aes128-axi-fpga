// aes_core testbench. Main tests:
//   1. the FIPS-197 known answer vector from vectors/fips197_kat.txt
//   2. every vector in vectors/random_1000.txt (key_load + encrypt each time)
//   2b. all 284 NIST AESAVS AES-128 encrypt known answer vectors
//      (GFSbox, KeySbox, VarKey, VarTxt) from vectors/aesavs_kat.txt. the
//      expected values there are NIST's own, not my model's
//   3. key reuse - load one key and encrypt several blocks without reloading,
//      since that's the case the AXI wrapper actually cares about. the first
//      three lines of random_1000.txt share the all zero key (gen_vectors
//      writes the edge cases as key x plaintext), so I reuse those.
//   4. reset and key wipe on every cycle of an expansion and an encryption.
//      nothing that could give the key away may be left in the flops
// Plus a cycle count check on the latency.
//
// gui: set tb_aes_core as sim top and Run Simulation. or from the repo root:
//   xvlog -sv rtl/sbox.sv rtl/subbytes.sv rtl/shiftrows.sv rtl/mixcolumns.sv
//              rtl/key_expand.sv rtl/aes_core.sv tb/tb_aes_core.sv
//   xelab tb_aes_core -s tb_aes_core_sim
//   xsim tb_aes_core_sim -R

`timescale 1ns / 1ps

module tb_aes_core;

    logic         clk = 0;
    logic         rst;
    logic         key_load, start, wipe = 0;
    logic [127:0] key, plaintext, ciphertext;
    logic         key_ready, done, busy;

    int errors = 0, n = 0;

    aes_core dut (
        .clk        (clk),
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

    always #5 clk = ~clk;  // 100 MHz

    // opens a vector file, repo root path first then the bare name (cli runs
    // from the repo root, the gui copies vectors into the sim dir)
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

    task load_key(input logic [127:0] k);
        key <= k;
        @(posedge clk);
        key_load <= 1'b1;
        @(posedge clk);
        key_load <= 1'b0;
        // edge not level - key_ready is still high from the last key at this
        // point, it doesn't drop until the fsm samples key_load
        @(posedge key_ready);
        @(posedge clk);
    endtask

    task encrypt(input logic [127:0] pt, input logic [127:0] exp_ct);
        plaintext <= pt;
        @(posedge clk);
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;
        @(posedge done);   // same deal, done is still high from the last block
        #1;
        if (ciphertext !== exp_ct) begin
            $display("FAIL: key=%032x pt=%032x -> %032x, expected %032x",
                     key, pt, ciphertext, exp_ct);
            errors++;
        end
        n++;
    endtask

    // looks straight at the flops, because the ports can't show this. a core
    // that only dropped key_ready would look exactly the same from outside
    task automatic check_wiped(input string what);
        if (dut.state_reg !== 128'h0 || dut.u_key_expand.prev !== 128'h0 ||
            dut.u_key_expand.round_keys !== 1408'h0) begin
            $display("FAIL: %s left something behind", what);
            errors++;
        end
        if (busy !== 1'b0 || done !== 1'b0 || key_ready !== 1'b0) begin
            $display("FAIL: %s, busy=%b done=%b key_ready=%b", what, busy, done, key_ready);
            errors++;
        end
    endtask

    logic [127:0] vk, vpt, vct;
    logic [127:0] reuse_pt [0:2], reuse_ct [0:2];
    int fd, cycles, nline, e0;

    // watchdog - a hang used to just spin forever, which in a scripted run
    // looks the same as still working
    initial begin
        #2ms;
        $display("FAIL: watchdog timeout, something hung");
        $finish;   // not $fatal - xsim -R stops at a prompt on $fatal
    end

    initial begin
        key_load = 1'b0;
        start    = 1'b0;
        rst      = 1'b1;
        repeat (2) @(posedge clk);
        rst <= 1'b0;

        // 0. start with no key loaded has to be ignored. this can't be seen
        //    through the axi tb - the wrapper gates START on KEY_READY the
        //    same way the core does, so the core's own gate only shows up
        //    here (mutation testing found it had no coverage at all)
        plaintext <= 128'h0;
        @(posedge clk);
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;
        repeat (4) @(posedge clk);
        if (busy !== 1'b0 || done !== 1'b0) begin
            $display("FAIL: start with no key did something (busy=%b done=%b)", busy, done);
            errors++;
        end

        // 1. FIPS-197 known answer test
        fd = open_vec("fips197_kat.txt");
        if ($fscanf(fd, "%h %h %h", vk, vpt, vct) != 3) begin
            $display("FAIL: bad fips197_kat.txt");
            $finish;
        end
        $fclose(fd);
        load_key(vk);
        encrypt(vpt, vct);
        if (errors == 0)
            $display("PASS: FIPS-197 KAT, ct = %032x", ciphertext);

        // latency check. counting posedges from the one that samples start to
        // the one where done goes high. that's 10, not 11 - the round 0
        // addroundkey happens on the same edge that accepts start. back to
        // back blocks still land 11 cycles apart because start can't be
        // accepted until the cycle after done.
        plaintext <= vpt;
        @(posedge clk);
        start <= 1'b1;
        @(posedge clk);        // start sampled here
        start  <= 1'b0;
        cycles  = 0;
        do begin
            @(posedge clk);
            #1;                // let done settle before looking at it
            cycles++;
        end while (!done);
        if (cycles != 10) begin
            $display("FAIL: start to done took %0d cycles, expected 10", cycles);
            errors++;
        end else begin
            $display("PASS: 10 cycles start to done (11 cycles per block)");
        end

        // 2. the random vectors, fresh key each time
        fd    = open_vec("random_1000.txt");
        nline = 0;
        while ($fscanf(fd, "%h %h %h", vk, vpt, vct) == 3) begin
            if (nline < 3) begin       // stash the first three for the reuse test
                reuse_pt[nline] = vpt;
                reuse_ct[nline] = vct;
            end
            nline++;
            load_key(vk);
            encrypt(vpt, vct);
        end
        $fclose(fd);
        $display("ran %0d vectors from random_1000.txt", nline);

        // 2b. NIST AESAVS known answer tests. GFSbox and VarTxt fix the key
        //     at 0 and walk the plaintext, KeySbox and VarKey fix the
        //     plaintext at 0 and walk the key, so between them every sbox
        //     input shows up on both the data path and the key schedule
        e0    = errors;
        fd    = open_vec("aesavs_kat.txt");
        nline = 0;
        while ($fscanf(fd, "%h %h %h", vk, vpt, vct) == 3) begin
            nline++;
            load_key(vk);
            encrypt(vpt, vct);
        end
        $fclose(fd);
        if (nline != 284) begin
            $display("FAIL: aesavs_kat.txt had %0d vectors, expected 284", nline);
            errors++;
        end else if (errors == e0) begin
            $display("PASS: all %0d NIST AESAVS known answer vectors", nline);
        end

        // 3. one key_load, several blocks - key_ready should stay up
        load_key(128'h0);              // the key those first three vectors share
        for (int i = 0; i < 3; i++) begin
            encrypt(reuse_pt[i], reuse_ct[i]);
            if (!key_ready) begin
                $display("FAIL: key_ready dropped after block %0d", i);
                errors++;
            end
        end

        // 4. reset partway through an encryption. the fsm has to land back in
        //    idle with the status lines clear, not finish the block or wedge
        //    somewhere. nothing covered this at all before.
        plaintext <= reuse_pt[0];
        @(posedge clk);
        start <= 1'b1;
        @(posedge clk);
        start <= 1'b0;
        repeat (4) @(posedge clk);     // ~4 rounds in
        if (!busy) begin
            $display("FAIL: expected to still be encrypting before the reset");
            errors++;
        end
        rst <= 1'b1;
        repeat (2) @(posedge clk);
        rst <= 1'b0;
        @(posedge clk);
        if (busy !== 1'b0 || done !== 1'b0 || key_ready !== 1'b0) begin
            $display("FAIL: after reset mid encryption busy=%b done=%b key_ready=%b",
                     busy, done, key_ready);
            errors++;
        end
        // and the core is still usable
        load_key(128'h0);
        encrypt(reuse_pt[0], reuse_ct[0]);

        // 5. same thing during key expansion
        key <= 128'h0;
        @(posedge clk);
        key_load <= 1'b1;
        @(posedge clk);
        key_load <= 1'b0;
        repeat (4) @(posedge clk);     // partway through the expansion
        if (!busy) begin
            $display("FAIL: expected to still be expanding before the reset");
            errors++;
        end
        rst <= 1'b1;
        repeat (2) @(posedge clk);
        rst <= 1'b0;
        @(posedge clk);
        if (busy !== 1'b0 || key_ready !== 1'b0) begin
            $display("FAIL: after reset mid expansion busy=%b key_ready=%b", busy, key_ready);
            errors++;
        end
        load_key(128'h0);
        encrypt(reuse_pt[1], reuse_ct[1]);
        $display("PASS: reset mid operation recovers (encrypt and expand)");

        // 6. wipe (and reset) on every single cycle, from the one where start
        //    or key_load goes in to a few after it's finished. at each one:
        //    nothing left behind, start does nothing, and the next key works
        e0 = errors;
        for (int use_rst = 0; use_rst < 2; use_rst++) begin
            for (int enc = 0; enc < 2; enc++) begin
                for (int t = 0; t < 14; t++) begin
                    load_key(vk);
                    plaintext <= vpt;
                    @(posedge clk);
                    for (int c = 0; c <= t; c++) begin
                        start    <= (c == 0) && (enc == 1);
                        key_load <= (c == 0) && (enc == 0);
                        wipe     <= (c == t) && (use_rst == 0);
                        rst      <= (c == t) && (use_rst == 1);
                        @(posedge clk);
                    end
                    start <= 1'b0; key_load <= 1'b0; wipe <= 1'b0; rst <= 1'b0;
                    #1;
                    check_wiped($sformatf("wipe on cycle %0d (encrypting=%0d, with reset=%0d)",
                                          t, enc, use_rst));
                    @(posedge clk);
                    start <= 1'b1;
                    @(posedge clk);
                    start <= 1'b0;
                    repeat (14) @(posedge clk);
                    check_wiped("start after a wipe");
                end
            end
        end
        load_key(vk);
        encrypt(vpt, vct);
        if (errors == e0)
            $display("PASS: wipe and reset clear the key on every cycle");

        if (errors == 0)
            $display("PASS: aes_core matches the model on all %0d blocks", n);
        else
            $display("FAIL: %0d mismatches out of %0d blocks", errors, n);
        $finish;
    end

endmodule
