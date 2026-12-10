// Phase-2 helper: proves that iverilog parses the .vec / .final formats.
// Usage: iverilog -o r vec_reader_check.v && vvp r +VEC=vectors/d02_home_and_steal_order
module vec_reader_check;
  integer fd, rc, n, nacc, nchk;
  reg [31:0] v, core, we, off, wdata, chk, exp, ph, jd;
  reg [31:0] f0, f1, f2, f3, f4, f5;
  reg [1023:0] base;
  initial begin
    if (!$value$plusargs("VEC=%s", base)) begin $display("need +VEC=<base>"); $finish; end
    fd = $fopen({base, ".vec"}, "r");
    if (fd == 0) begin $display("cannot open %0s.vec", base); $finish; end
    n = 0; nacc = 0; nchk = 0;
    while (!$feof(fd)) begin
      rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h\n", v, core, we, off, wdata, chk, exp, ph, jd);
      if (rc == 9) begin
        n = n + 1;
        if (v) nacc = nacc + 1;
        if (chk != 0) nchk = nchk + 1;
      end
    end
    $fclose(fd);
    fd = $fopen({base, ".final"}, "r");
    rc = $fscanf(fd, "%h %h %h %h %h %h\n", f0, f1, f2, f3, f4, f5);
    $display("cycles=%0d accesses=%0d checked_reads=%0d final: now=%0d phase=%0d finished=%0d ntotal=%0d",
             n, nacc, nchk, f0, f1, f3, f5);
    $fclose(fd);
    $finish;
  end
endmodule
