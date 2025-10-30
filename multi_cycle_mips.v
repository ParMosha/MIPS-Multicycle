`timescale 1ns/100ps

    `define ADD  3'b000
    `define SUB  3'b001
    `define SLT  3'b010
    `define SLTU 3'b011
    `define AND  3'b100
    `define XOR  3'b101
    `define OR   3'b110
    `define NOR  3'b111

		`default_nettype none

module multi_cycle_mips(

    input wire clk,
    input wire reset,

    // Memory Ports
    output wire  [31:0] mem_addr,
    input  wire  [31:0] mem_read_data,
    output wire  [31:0] mem_write_data,
    output wire        mem_read,
    output wire        mem_write
);

    // Data Path Registers
    reg MRE, MWE;
    reg [31:0] A, B, PC, IR, MDR, MAR;

    // Data Path Control Lines, don't forget, regs are not always register !!
    reg setMRE, clrMRE, setMWE, clrMWE;
    reg Awrt, Bwrt, RFwrt, PCwrt, IRwrt, MDRwrt, MARwrt;

    reg hi_lo_wrt;
    reg HI_LO_to_Reg;
    // Memory Ports Bindings
    assign mem_addr = MAR;
    assign mem_read = MRE;
    assign mem_write = MWE;
    assign mem_write_data = B;

    // Mux & ALU Control Line
    reg [2:0] aluOp;
    reg [2:0] aluSelB;
    reg SgnExt, aluSelA, MemtoReg, IorD;
    reg [1:0] RegDst;
    reg SavePC;
    
    //hi_lo
    reg [63:0] hi_lo; // 32 msb hi, 32 lsb lo
    reg which_hi_lo; // 0 for hi, 1 for lo
    wire [31:0] hi_lo_out = which_hi_lo ? hi_lo[31:0] : hi_lo[63:32];
    

    wire [63:0] mult_result;
    wire        mult_ready;
    reg         mult_start;



    //jump
    reg has_jump;
    wire [31:0] jump_target = {PC[31:28], IR[25:0], 2'b00};

    // Wiring
    wire aluZero; 
    wire [31:0] aluResult, RD1, RD2;
    wire [4:0] RR1 = IR[25:21];
    wire [4:0] RR2 = IR[20:16];

    wire [31:0] WD = HI_LO_to_Reg ? hi_lo_out :
                     (SavePC ? PC : (MemtoReg ? MDR : aluResult));

    wire [4:0] WR;
    assign WR = (RegDst == 2'b11) ? 5'd31     :
                (RegDst == 2'b01) ? IR[15:11] :
                                    IR[20:16];
        multiplier32 multiplier (
        .clk(clk),
        .start(mult_start),
        .A(A),
        .B(B),
        .Product(mult_result),
        .ready(mult_ready)
    );
     // Clocked Registers
     always @( posedge clk ) begin
         if( hi_lo_wrt )
             hi_lo <= #0.1 mult_result;
     if (reset) begin
         PC    <= #0.1 32'h00000000;
         hi_lo <= #0.1 64'h0;
     end 
     else begin
         if (PCwrt) begin
             PC <= #0.1 has_jump ? jump_target : aluResult;
         end
         if (hi_lo_wrt) begin
             hi_lo <= #0.1 mult_result;
         end
     end
         

         if( Awrt ) A <= #0.1 RD1;
         if( Bwrt ) B <= #0.1 RD2;

         if( MARwrt ) MAR <= #0.1 IorD ? aluResult : PC;

         if( IRwrt ) IR <= #0.1 mem_read_data;
         if( MDRwrt ) MDR <= #0.1 mem_read_data;

         if( reset | clrMRE ) MRE <= #0.1 1'b0;
             else if( setMRE) MRE <= #0.1 1'b1;

         if( reset | clrMWE ) MWE <= #0.1 1'b0;
             else if( setMWE) MWE <= #0.1 1'b1;
     end

    // Register File
    reg_file rf(
        .write( RFwrt ),
        .*
    );

    // Sign/Zero Extension
    wire [31:0] extended_immediate = SgnExt ? {{16{IR[15]}}, IR[15:0]} : {16'h0000, IR[15:0]};
    
    //lui
    reg LUImode;
    wire [31:0] lui_upper = {IR[15:0], 16'h0000};
    wire [31:0] SZout = LUImode ? lui_upper : extended_immediate;
    
    // ALU-A Mux
    wire [31:0] aluA = aluSelA ? A : PC;

    // ALU-B Mux
    reg [31:0] aluB;
    always @(*)
    case (aluSelB)
        3'b000: aluB = B;
        3'b001: aluB = 32'h4;
        3'b010: aluB = SZout;
        3'b011: aluB = SZout << 2;
        3'b100: aluB = 32'h0;
        default : aluB = 32'hxxxxxxxx;
    endcase

    my_alu alu(
        .A( aluA ),
        .B( aluB ),
        .Op( aluOp ),
        .X( aluResult ),
        .Z( aluZero )
    );

    // Controller Starts Here
    reg [4:0] state, nxt_state;

    localparam
        RESET = 0, FETCH1 = 1, FETCH2 = 2, FETCH3 = 3, DECODE = 4,
        EX_ALU_R = 7, EX_ALU_I = 8,
        EX_LW_1 = 11, EX_LW_2 = 12, EX_LW_3 = 13, EX_LW_4 = 14, EX_LW_5 = 15,
        EX_MULT_1 = 16, EX_MULT_2 = 17, // States for multiplication
        EX_MFHI_LO = 18,
        EX_SW_1 = 21, EX_SW_2 = 22, EX_SW_3 = 23,
        EX_BRA_1 = 25, EX_BRA_2 = 26, EX_LUI_1=27, EX_J = 28,
        EX_JRandJALR = 30;

    always @(posedge clk)
        if(reset)
            state <= #0.1 RESET;
        else
            state <= #0.1 nxt_state;

    task PrepareFetch;
        begin
            IorD = 0;
            setMRE = 1;
            MARwrt = 1;
            nxt_state = FETCH1;
        end
    endtask

    always @( * ) begin
        nxt_state = 'bx;
        SgnExt = 'bx; IorD = 'bx;
        MemtoReg = 'bx;
        aluSelA = 'bx; aluSelB = 'bx; aluOp = 'bx;
        RegDst = 2'bxx;
        SavePC = 0;

        PCwrt = 0;
        Awrt = 0; Bwrt = 0;
        RFwrt = 0; IRwrt = 0;
        MDRwrt = 0; MARwrt = 0;
        setMRE = 0; clrMRE = 0;
        setMWE = 0; clrMWE = 0;
        LUImode= 0;
        has_jump=0;
        hi_lo_wrt = 0;
        HI_LO_to_Reg = 0;
        which_hi_lo = 0;

        mult_start = 0;

        case(state)
            RESET:
                PrepareFetch;

            FETCH1:
                nxt_state = FETCH2;

            FETCH2:
                nxt_state = FETCH3;

            FETCH3: begin
                IRwrt = 1;
                PCwrt = 1;
                clrMRE = 1;
                aluSelA = 0;
                aluSelB = 3'b001;
                aluOp = `ADD;
                nxt_state = DECODE;
            end

            DECODE: begin
                Awrt = 1;
                Bwrt = 1;
                case( IR[31:26] )
                    6'b000_000:
                        case( IR[5:3] )
                            3'b001: nxt_state = EX_JRandJALR;
                            3'b100, 3'b101: nxt_state = EX_ALU_R;
                            // This is the multu instruction
                            3'b011: nxt_state = EX_MULT_1;
                            3'b010: nxt_state = EX_MFHI_LO;
                            default: nxt_state = RESET;
                        endcase
                    6'b001_000, 6'b001_001, 6'b001_010, 6'b001_011,
                    6'b001_100, 6'b001_101, 6'b001_110:
                        nxt_state = EX_ALU_I;
                    6'b001_111: nxt_state = EX_LUI_1;
                    6'b100_011: nxt_state = EX_LW_1;
                    6'b101_011: nxt_state = EX_SW_1;
                    6'b000_100, 6'b000_101: nxt_state = EX_BRA_1;
                    6'b000010,  6'b000011: nxt_state = EX_J;
                    default: nxt_state = RESET;
                endcase
            end

            EX_MULT_1: begin
                aluSelA=1;
                aluSelB=3'b000;
                mult_start = 1;         
                nxt_state = EX_MULT_2;  
            end


            EX_MULT_2: begin
                aluSelA=1;
                aluSelB=3'b000;
                if (mult_ready) begin    
                    hi_lo_wrt = 1;        
                    nxt_state = RESET;   
                end else begin
                    nxt_state = EX_MULT_2;
                end
            end

            EX_MFHI_LO: begin
                RFwrt = 1;
                RegDst = 2'b01;
                HI_LO_to_Reg = 1;
                which_hi_lo = (IR[5:0] == 6'b010010); // 1 for mflo, 0 for mfhi
                nxt_state = RESET;
            end
            EX_JRandJALR: begin
                PCwrt   = 1;
                aluSelA = 1;
                aluSelB = 3'b100;
                aluOp   = `ADD;

                if (IR[5:0] == 6'b001_000) begin // jr
                end
                else if (IR[5:0] == 6'b001_001) begin // jalr
                    RFwrt    = 1;
                    SavePC   = 1;
                    RegDst   = 2'b01;
                end
                nxt_state = RESET;
            end

            EX_ALU_R: begin
                aluSelA = 1; aluSelB = 3'b000;
                RFwrt = 1; RegDst = 2'b01; MemtoReg = 0;
                case (IR[5:0])
                    6'b100_000, 6'b100_001: aluOp = `ADD;
                    6'b100_010, 6'b100_011: aluOp = `SUB;
                    6'b100_100: aluOp = `AND;
                    6'b100_101: aluOp = `OR;
                    6'b100_110: aluOp = `XOR;
                    6'b100_111: aluOp = `NOR;
                    6'b101_010: aluOp = `SLT;
                    6'b101_011: aluOp = `SLTU;
                endcase
                nxt_state = RESET;
            end

            EX_ALU_I: begin
                aluSelA = 1; aluSelB = 3'b010;
                RFwrt = 1; RegDst = 2'b00; MemtoReg = 0;
                case (IR[28:26])
                    3'b000, 3'b001: begin aluOp = `ADD; SgnExt = 1; end
                    3'b010: begin aluOp = `SLT; SgnExt = 1; end
                    3'b011: begin aluOp = `SLTU; SgnExt = 1; end
                    3'b100: begin aluOp = `AND; SgnExt = 0; end
                    3'b101: begin aluOp = `OR; SgnExt = 0; end
                    3'b110: begin aluOp = `XOR; SgnExt = 0; end
                endcase
                nxt_state = RESET;
            end

            EX_LW_1: begin
                IorD = 1; MARwrt = 1; setMRE = 1;
                aluSelA = 1; aluSelB = 3'b010;
                SgnExt = 1; aluOp = `ADD;
                nxt_state = EX_LW_2;
            end
            EX_LW_2: nxt_state = EX_LW_3;
            EX_LW_3: nxt_state = EX_LW_4;
            EX_LW_4: begin MDRwrt = 1; clrMRE = 1; nxt_state = EX_LW_5; end
            EX_LW_5: begin
                RFwrt = 1;
                RegDst = 2'b00; MemtoReg = 1;
                nxt_state = RESET;
            end

            EX_SW_1: begin
                MARwrt = 1; IorD = 1; setMWE = 1;
                aluSelA = 1; aluSelB = 3'b010;
                aluOp = `ADD; SgnExt = 1;
                nxt_state = EX_SW_2;
            end
            EX_SW_2: begin clrMWE = 1; nxt_state = EX_SW_3; end
            EX_SW_3: nxt_state = RESET;

            EX_BRA_1: begin
                SgnExt = 1; aluOp = `SUB;
                aluSelA = 1; aluSelB = 3'b000;
                nxt_state = RESET;
                if ((IR[31:26] == 6'b000_100 && aluZero) ||
                    (IR[31:26] == 6'b000_101 && !aluZero)) begin
                    nxt_state = EX_BRA_2;
                end
            end
            EX_BRA_2: begin
                PCwrt=1;
                aluSelA = 0; aluSelB = 3'b011;
                aluOp = `ADD; SgnExt = 1;
                nxt_state = RESET;
            end

            EX_LUI_1: begin
                LUImode = 1'b1; IorD = 0;
                aluSelA = 1; aluSelB = 3'b010;
                aluOp = `OR; SgnExt = 0;
                RFwrt = 1; RegDst = 2'b00; MemtoReg = 0;
                nxt_state = RESET;
            end

            EX_J: begin
                has_jump = 1'b1;
                PCwrt = 1;
                if (IR[31:26] == 6'b000011) begin // jal
                    RFwrt    = 1;
                    SavePC   = 1;
                    RegDst   = 2'b11;
                end
                nxt_state = RESET;
            end
            
        endcase
    end
endmodule

//==============================================================================


module multiplier32(
  input wire clk,
  input wire start,
  input wire [31:0] A,
  input wire [31:0] B,
  output reg [63:0] Product,
  output wire ready
);

  reg [31:0] Multiplicand;
  reg [5:0]  counter;

  wire [31:0] adder_in;
  wire [32:0] sum;

  assign ready = counter[5];

  assign adder_in = Product[0] ? Multiplicand : 32'b0;

  assign sum = Product[63:32] + adder_in;

  always @(posedge clk) begin
    if (start) begin
      counter <= 0;
      Product <= {32'b0, B};
      Multiplicand <= A;
    end else if (counter < 32) begin
      counter <= counter + 1;
      Product <= {sum, Product[31:1]};
    end
  end

endmodule

//==============================================================================

module my_alu(
    input wire  [2:0] Op,
    input wire  [31:0] A,
    input wire  [31:0] B,
    output wire [31:0] X,
    output wire        Z
);
    wire sub = Op != `ADD;
    wire [31:0] bb = sub ? ~B : B;
    wire [32:0] sum = A + bb + sub;
    wire sltu = ! sum[32];
    wire v = sub ? ( A[31] != B[31] && A[31] != sum[31] )
                 : ( A[31] == B[31] && A[31] != sum[31] );
    wire slt = v ^ sum[31];
    reg [31:0] x;

    always @( * )
        case( Op )
            `ADD : x = sum;
            `SUB : x = sum;
            `SLT : x = slt;
            `SLTU: x = sltu;
            `AND : x = A & B;
            `OR  : x = A | B;
            `NOR : x = ~(A | B);
            `XOR : x = A ^ B;
            default : x = 32'hxxxxxxxx;
        endcase

    assign #2 X = x;
    assign #2 Z = x == 32'h00000000;

endmodule

//==============================================================================

module reg_file(
    input  wire clk,
    input  wire write,
    input  wire [4:0] WR,
    input  wire [31:0] WD,
    input  wire [4:0] RR1,
    input  wire [4:0] RR2,
    output wire [31:0] RD1,
    output wire [31:0] RD2
);
    reg [31:0] rf_data [0:31];

    assign #2 RD1 = rf_data[ RR1 ];
    assign #2 RD2 = rf_data[ RR2 ];

    always @( posedge clk ) begin
        if ( write )
            rf_data[ WR ] <= WD;

        rf_data[0] <= 32'h00000000;
    end
endmodule