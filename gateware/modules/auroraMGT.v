/*
 * Aurora 64b66b MGT wrapper
 *
 * The module handles the sync clock and user clock according the value of the
 * INTERNAL_MMCM parameter:
 * - INTERNAL_MMCM = 'false':
 *     The clock syncClkIn and userClkIn are used and forwarded to userClkOut
 *     and syncClkOut.
 * - INTERNAL_MMCM = 'true':
 *     The clock is generated using the internal MMCM and propagated to the
 *     outside via userClkOut and syncClkOut.
 *
 */

module auroraMGT #(
    parameter  MMCM_MULT            = 14,
    parameter  MMCM_DIVIDE          = 1,
    parameter  MMCM_CLK_PERIOD      = 10.240,
    parameter  MMCM_OUT0_DIVIDE     = 28,
    parameter  MMCM_OUT1_DIVIDE     = 14,
    parameter  MMCM_OUT2_DIVIDE     = 20,
    parameter  MMCM_OUT3_DIVIDE     = 8,
    parameter  WITH_GT_COMMON       = "false",
    parameter  FPGA_FAMILY          = "7series",
    parameter  DEBUG                = "false",
    parameter  AURORA_LINK_SPEED    = "3.125",
    parameter  MGT_PROTOCOL         = "AURORA_64B66B",
    parameter  INTERNAL_MMCM        = "false",
    parameter  ALLOW_MMCM_RESET     = "false"
    ) (
    /* CSR */
    input               sysClk,
    input               mgtCSRstrobe,
    output     [31:0]   mgtCSR,
    input      [31:0]   GPIO_OUT,
    output              mgtResetOut,

    /* MGT Clocks */
    input               initClkIn,
    input               refClkIn,
    input               syncClkIn,
    input               userClkIn,
    input               userClk2xIn,
    output              userClkOut,
    output              userClk2xOut,
    output              syncClkOut,
    input               mmcmNotLockedIn,
    output              mmcmNotLockedOut,
    output              txOutClk,
    output              txOutClkClr,

    // Use these if WITH_GT_COMMON == false and AURORA_LINK_SPEED > 6.6
    input               qpllrefclklost_in,
    input               qpllclk_in,
    input               qpllrefclk_in,
    // Use these if WITH_GT_COMMON == true and AURORA_LINK_SPEED > 6.6
    output              qpllrefclklost_out,
    output              qpllclk_out,
    output              qpllrefclk_out,

    /* MGT pins */
    output              tx_p,
    output              tx_n,
    input               rx_p,
    input               rx_n,

    /* AXI interface */
    output     [63:0]   axiRXtdata,
    output      [7:0]   axiRXtkeep,
    output              axiRXtlast,
    output              axiRXtvalid,
    input      [63:0]   axiTXtdata,
    input       [7:0]   axiTXtkeep,
    input               axiTXtvalid,
    input               axiTXtlast,
    output              axiTXtready,
    output              axiCrcPass,
    output              axiCrcValid,

    /* Status from aurora core */
    output              mgtHardErr,
    output              mgtSoftErr,
    output              mgtLaneUp,
    output              mgtChannelUp,
    output              mgtTxResetDone,
    output              mgtRxResetDone,
    output              mgtMmcmNotLocked
);

generate
    if (FPGA_FAMILY != "7series" && FPGA_FAMILY != "ultrascaleplus") begin
        FPGA_FAMILY_unsupported error();
    end
endgenerate

generate
    if(MGT_PROTOCOL != "AURORA_64B66B" && MGT_PROTOCOL != "AURORA_8B10B") begin
        MGT_PROTOCOL_unsupported_AURORA_8B10B_OR_64B66B_ALLOWED error();
    end
endgenerate

generate
    if (AURORA_LINK_SPEED != "3.125" && AURORA_LINK_SPEED != "8.000") begin
        AURORA_LINK_SPEED_unsupported error();
    end
endgenerate

generate
    if(WITH_GT_COMMON != "true" && WITH_GT_COMMON != "false") begin
        WITH_GT_COMMON_unsupported_TRUE_or_false_ALLOWED error();
    end
endgenerate

//////////////////////////////////////////////////////////////////////////////
// Parameters
localparam GT_CONTROL_REG_WIDTH    = 6;
localparam GT_STATUS_REG_WIDTH     = 12;
// Control signal initial state
localparam POWER_DOWN_INIT_STATE   = 1'b0;
localparam RESET_INIT_STATE        = 1'b0;
localparam GT_RESET_INIT_STATE     = 1'b0;
localparam TX_POLARITY_INIT_STATE  = 1'b0;
localparam TX_PMA_RESET_INIT_STATE = 1'b0;
localparam TX_PCS_RESET_INIT_STATE = 1'b0;
// Clock
wire mmcmNotLocked, cpllLock, mmcmClkInLock;
wire txOutClkClrUnbuf, txOutClkUnbuf, userClkMMCM, userClk2xMMCM, syncClkMMCM;
wire refClk = refClkIn;
wire initClk;
// Controls
wire reset, gtReset, powerDown, txPolarity, txPMAreset, txPCSreset;
wire sysReset, sysGtReset, sysPowerDown, sysTxPolarity, sysTxPMAreset, sysTxPCSreset;
// Errors and status
wire gtPllLock, hardErr, softErr, laneUp, channelUp, sysCrcPass,
     gtCrcValid, gtCrcPass, txResetDone, rxResetDone;
(*ASYNC_REG="true"*) reg sysHardErr, sysHardErr_m,
                         sysSoftErr,  sysSoftErr_m,
                         sysLaneUp,  sysLaneUp_m,
                         sysChannelUP,  sysChannelUP_m,
                         sysCrcValid,  sysCrcValid_m,
                         sysGtCrcPass,  sysGtCrcPass_m,
                         sysTxResetDone,  sysTxResetDone_m,
                         sysRxResetDone,  sysRxResetDone_m,
                         sysMmcmNotLocked, sysMmcmNotLocked_m;
wire [1:0] txBufStatus;
wire [2:0] rxBufStatus;

/* AXI 32-bit interface */
wire [31:0] axiTXtdata32;
wire  [3:0] axiTXtkeep32;
wire        axiTXtvalid32;
wire        axiTXtlast32;
wire        axiTXtready32;
wire [31:0] axiRXtdata32;
wire  [3:0] axiRXtkeep32;
wire        axiRXtvalid32;
wire        axiRXtlast32;
wire        axiRXtready32;

//////////////////////////////////////////////////////////////////////////////
// Sync clock and User clock generation
if (INTERNAL_MMCM == "true") begin
    if (ALLOW_MMCM_RESET == "true") begin
        assign mmcmClkInLock = gtPllLock;
    end else if (ALLOW_MMCM_RESET == "false") begin
        assign mmcmClkInLock = cpllLock;
    end else begin
        ERROR_ALLOW_MMCM_RESET_IS_NEITHER_TRUE_OR_FALSE();
    end
    auroraMMCM #(
        .FPGA_FAMILY  (FPGA_FAMILY),
        .MULT         (MMCM_MULT),
        .DIVIDE       (MMCM_DIVIDE),
        .CLK_PERIOD   (MMCM_CLK_PERIOD),
        .OUT0_DIVIDE  (MMCM_OUT0_DIVIDE),
        .OUT1_DIVIDE  (MMCM_OUT1_DIVIDE),
        .OUT2_DIVIDE  (MMCM_OUT2_DIVIDE),
        .OUT3_DIVIDE  (MMCM_OUT3_DIVIDE)
    )
    auroraCWmmcm (
        .TX_CLK(txOutClkUnbuf),         // input
        .TX_CLK_CLR(txOutClkClrUnbuf),  // input
        .CLK_LOCKED(mmcmClkInLock),     // input
        .USER_CLK(userClkMMCM),         // output
        .USER_CLK_2X(userClk2xMMCM),    // output
        .SYNC_CLK(syncClkMMCM),         // output
        .MMCM_NOT_LOCKED(mmcmNotLocked) // output
    );
    assign userClkOut = userClkMMCM;
    assign userClk2xOut = userClk2xMMCM;
    assign syncClkOut = syncClkMMCM;
end else if (INTERNAL_MMCM == "false") begin
    assign userClkOut = userClkIn;
    assign userClk2xOut = userClk2xIn;
    assign syncClkOut = syncClkIn;
    assign mmcmNotLocked = mmcmNotLockedIn;
end else begin
    ERROR_INTERNAL_MMCM_ONLY_TRUE_OR_FALSE_ALLOWED err();
end

assign mmcmNotLockedOut = mmcmNotLocked;
assign txOutClkClr = txOutClkClrUnbuf;

//////////////////////////////////////////////////////////////////////////////
// Status and control signals
/* MGT control signals table
 __________________________________________________________________________
| GPIO INDEX  |  HEX VALUE   |          MGT INDEX        | MGT CONNECTIONS |
|-------------|--------------|---------------------------|-----------------|
| GPIO_OUT[5] | (0x00000020) | mgtControl[5], mgtCSR[17] | txPolarity      |
| GPIO_OUT[4] | (0x00000010) | mgtControl[4], mgtCSR[16] | txPMAreset      |
|-------------|--------------|---------------------------|-----------------|
| GPIO_OUT[3] | (0x00000008) | mgtControl[3], mgtCSR[15] | txPCSreset      |
| GPIO_OUT[2] | (0x00000004) | mgtControl[2], mgtCSR[14] | gtReset         |
| GPIO_OUT[1] | (0x00000002) | mgtControl[1], mgtCSR[13] | reset           |
| GPIO_OUT[0] | (0x00000001) | mgtControl[0], mgtCSR[12] | powerDown       |
'--------------------------------------------------------------------------' */

/* MGT status signals table
 _________________________________________________________________
| GPIO INDEX  |  HEX VALUE   |    MGT INDEX     | MGT CONNECTIONS |
|-------------|--------------|------------------|-----------------|
| GPIO_IN[11] | (0x00000800) |    mgtCSR[11]    | hardErr         |
| GPIO_IN[10] | (0x00000400) |    mgtCSR[10]    | softErr         |
| GPIO_IN[9]  | (0x00000200) |    mgtCSR[9]     | laneUp          |
| GPIO_IN[8]  | (0x00000100) |    mgtCSR[8]     | channelUp       |
|-------------|--------------|------------------|-----------------|
| GPIO_IN[7]  | (0x00000080) |    mgtCSR[7]     |    ---          |
| GPIO_IN[6]  | (0x00000040) |    mgtCSR[6]     | gtCrcValid      |
| GPIO_IN[5]  | (0x00000020) |    mgtCSR[5]     | gtCrcPass       |
| GPIO_IN[4]  | (0x00000010) |    mgtCSR[4]     | txResetDone     |
|-------------|--------------|------------------|-----------------|
| GPIO_IN[3]  | (0x00000008) |    mgtCSR[3]     | rxResetDone     |
| GPIO_IN[2]  | (0x00000004) |    mgtCSR[2]     | mmcmNotLocked   |
| GPIO_IN[1]  | (0x00000002) |    mgtCSR[1]     | gtPllLock       |
| GPIO_IN[0]  | (0x00000001) |    mgtCSR[0]     | cpllLock        |
'-----------------------------------------------------------------'
*/

assign sysCrcPass = sysCrcValid? sysGtCrcPass : 1'b0;
assign axiCrcPass = gtCrcPass;
assign axiCrcValid = gtCrcValid;

assign mgtHardErr         = hardErr;
assign mgtSoftErr         = softErr;
assign mgtLaneUp          = laneUp;
assign mgtChannelUp       = channelUp;
assign mgtTxResetDone     = txResetDone;
assign mgtRxResetDone     = rxResetDone;
assign mgtMmcmNotLocked   = mmcmNotLocked;
assign mgtResetOut        = reset;

reg [GT_CONTROL_REG_WIDTH-1:0] mgtControl = {TX_POLARITY_INIT_STATE,
                                             TX_PMA_RESET_INIT_STATE,
                                             TX_PCS_RESET_INIT_STATE,
                                             GT_RESET_INIT_STATE,
                                             RESET_INIT_STATE,
                                             POWER_DOWN_INIT_STATE};
assign {sysTxPolarity,
        sysTxPMAreset,
        sysTxPCSreset,
        sysGtReset,
        sysReset,
        sysPowerDown} = mgtControl;

forwardMultiCDC #(
    .DATA_WIDTH(GT_CONTROL_REG_WIDTH)
)
  forwardSysToInitClk (
    .dataIn({
        sysTxPolarity,
        sysTxPMAreset,
        sysTxPCSreset,
        sysGtReset,
        sysReset,
        sysPowerDown
    }),
    .clk(initClk),
    .dataOut({
        txPolarity,
        txPMAreset,
        txPCSreset,
        gtReset,
        reset,
        powerDown
    })
);

wire [GT_STATUS_REG_WIDTH-1:0] mgtStatus;
assign mgtStatus = {sysHardErr,
                    sysSoftErr,
                    sysLaneUp,
                    sysChannelUP,
                    sysCrcPass,
                    sysCrcValid,
                    sysGtCrcPass,
                    sysTxResetDone,
                    sysRxResetDone,
                    sysMmcmNotLocked,
                    gtPllLock,
                    cpllLock};

assign mgtCSR = {{32-GT_CONTROL_REG_WIDTH-GT_STATUS_REG_WIDTH{1'b0}},
                  mgtControl, mgtStatus};

always @(posedge sysClk) begin
    if (mgtCSRstrobe) begin
        mgtControl <= GPIO_OUT[GT_CONTROL_REG_WIDTH-1:0];
    end
end

/* MGT Control CDC from userClk to sysClk */
always @(posedge sysClk) begin
    sysHardErr <= sysHardErr_m;
    sysHardErr_m <= hardErr;
    sysSoftErr <= sysSoftErr_m;
    sysSoftErr_m <= softErr;
    sysLaneUp <= sysLaneUp_m;
    sysLaneUp_m <= laneUp;
    sysChannelUP <= sysChannelUP_m;
    sysChannelUP_m <= channelUp;
    sysCrcValid <= sysCrcValid_m;
    sysCrcValid_m <= gtCrcValid;
    sysGtCrcPass <= sysGtCrcPass_m;
    sysGtCrcPass_m <= gtCrcPass;
    sysTxResetDone <= sysTxResetDone_m;
    sysTxResetDone_m <= txResetDone;
    sysRxResetDone <= sysRxResetDone_m;
    sysRxResetDone_m <= rxResetDone;
    sysMmcmNotLocked <= sysMmcmNotLocked_m;
    sysMmcmNotLocked_m <= mmcmNotLocked;
end

////////////////////////////////////////////////////////////////////////////////
// Debugging
`ifndef SIMULATE
if (DEBUG == "true") begin
    ila_td400_s4096_cap ila_auroraMGT_inst (
        .clk(userClk2xOut),
        .probe0({
            axiTXtdata32,
            axiTXtkeep32,
            axiTXtvalid32,
            axiTXtlast32,
            axiTXtready32,
            axiRXtdata32,
            axiRXtkeep32,
            axiRXtvalid32,
            axiRXtlast32,
            axiTXtdata,
            axiTXtkeep,
            axiTXtlast,
            axiTXtvalid,
            axiTXtready,
            axiRXtdata,
            axiRXtkeep,
            axiRXtlast,
            axiRXtvalid,
            gtPllLock,
            mmcmNotLocked,
            powerDown,
            reset,
            gtReset,
            txPolarity,
            txPMAreset,
            txPCSreset,
            hardErr,
            softErr,
            laneUp,
            channelUp,
            gtCrcValid,
            gtCrcPass,
            txResetDone,
            rxResetDone,
            cpllLock,
            rxBufStatus,
            txBufStatus,
            mgtCSRstrobe
        }) // [399:0]
    );
end
`endif // `ifndef SIMULATE

////////////////////////////////////////////////////////////////////////////////
// Aurora IP instance
generate
if (FPGA_FAMILY == "7series") begin

    assign initClk = sysClk;
    assign txOutClkClrUnbuf = 1'b0;

    BUFG txoutclk_inst
    (
        .I(txOutClkUnbuf),
        .O(txOutClk)
    );

    if (MGT_PROTOCOL == "AURORA_64B66B") begin

        // Unused if AURORA 64b66b
        assign axiTXtdata32 = 0;
        assign axiTXtkeep32 = 0;
        assign axiTXtvalid32 = 0;
        assign axiTXtlast32 = 0;
        assign axiTXtready32 = 0;
        assign axiRXtdata32 = 0;
        assign axiRXtkeep32 = 0;
        assign axiRXtvalid32 = 0;
        assign axiRXtlast32 = 0;
        assign axiRXtready32 = 0;

        `ifndef SIMULATE
        if (AURORA_LINK_SPEED == "3.125") begin
            aurora64b66b aurora64b66bInst (
                // TX AXI4-S Interface
                .s_axi_tx_tdata(axiTXtdata),        // input  [0:63]
                .s_axi_tx_tkeep(axiTXtkeep),        // input  [0:7]
                .s_axi_tx_tlast(axiTXtlast),        // input
                .s_axi_tx_tvalid(axiTXtvalid),      // input
                .s_axi_tx_tready(axiTXtready),      // output
                // RX AXI4-S Interface
                .m_axi_rx_tdata(axiRXtdata),        // output [0:63]
                .m_axi_rx_tkeep(axiRXtkeep),        // output [0:7]
                .m_axi_rx_tlast(axiRXtlast),        // output
                .m_axi_rx_tvalid(axiRXtvalid),      // output
                // GTX Serial I/O
                .rxp(rx_p),                         // input
                .rxn(rx_n),                         // input
                .txp(tx_p),                         // output
                .txn(tx_n),                         // output
                //GTX Reference Clock Interface
                .refclk1_in(refClk),                // input
                .hard_err(hardErr),                 // output
                .soft_err(softErr),                 // output
                // Status
                .channel_up(channelUp),             // output
                .lane_up(laneUp),                   // output
                .crc_pass_fail_n(gtCrcPass),        // output
                .crc_valid(gtCrcValid),             // output
                // System Interface
                .mmcm_not_locked(mmcmNotLocked),    // input
                .user_clk(userClkOut),              // input
                .sync_clk(syncClkOut),              // input
                .reset_pb(reset),                   // input
                .gt_rxcdrovrden_in(1'b0),           // input
                .power_down(powerDown),             // input
                .loopback(3'b0),                    // input [2:0]
                .pma_init(gtReset),                 // input
                .gt_pll_lock(gtPllLock),            // output
                .drp_clk_in(initClk),               // input
                // GT quad assignment
                .gt_qpllclk_quad1_in(1'b0),         // input
                .gt_qpllrefclk_quad1_in(1'b0),      // input
                // GT DRP Ports
                .drpaddr_in(9'b0),                  // input  [8:0]
                .drpdi_in(16'b0),                   // input  [15:0]
                .drpen_in(1'b0),                    // input
                .drpwe_in(1'b0),                    // input
                .drpdo_out(),                       // output [15:0]
                .drprdy_out(),                      // output
                .init_clk(initClk),                 // input
                .link_reset_out(),                  // output
                .gt_rxusrclk_out(),                 // output
                //------------------------ RX Margin Analysis Ports ------------------------
                .gt0_eyescandataerror_out(),        // output
                .gt0_eyescanreset_in(1'b0),         // input
                .gt0_eyescantrigger_in(1'b0),       // input
                //------------------- Receive Ports - RX Equalizer Ports -------------------
                .gt0_rxcdrhold_in(1'b0),            // input
                .gt0_rxlpmhfovrden_in(1'b0),        // input
                .gt0_rxdfeagchold_in(1'b0),         // input
                .gt0_rxdfeagcovrden_in(1'b0),       // input
                .gt0_rxdfelfhold_in(1'b0),          // input
                .gt0_rxdfelpmreset_in(1'b0),        // input
                .gt0_rxlpmlfklovrden_in(1'b0),      // input
                .gt0_rxmonitorout_out(),            // output [6:0]
                .gt0_rxmonitorsel_in(2'b0),         // input  [1:0]
                .gt0_rxlpmen_in(1'b1),              // input
                .gt0_rxpmareset_in(1'b0),           // input
                .gt0_rxpcsreset_in(1'b0),           // input
                .gt0_rxbufreset_in(1'b0),           // input
                .gt0_rxprbssel_in(3'b0),            // input  [2:0]
                .gt0_rxprbserr_out(),               // output
                .gt0_rxprbscntreset_in(1'b0),       // input
                .gt0_rxresetdone_out(rxResetDone),  // output
                .gt0_rxbufstatus_out(rxBufStatus),  // output [2:0]
                //---------------------- TX Configurable Driver Ports ----------------------
                .gt0_txpostcursor_in(5'b0),         // input  [4:0]
                .gt0_txdiffctrl_in(4'b1000),        // input  [3:0]
                .gt0_txmaincursor_in(7'b0),         // input  [6:0]
                .gt0_txprecursor_in(5'b0),          // input  [4:0]
                //--------------- Transmit Ports - TX Polarity Control Ports ---------------
                .gt0_txpolarity_in(txPolarity),     // input
                .gt0_txinhibit_in(1'b0),            // input
                .gt0_txpmareset_in(txPMAreset),     // input
                .gt0_txpcsreset_in(txPCSreset),     // input
                .gt0_txprbssel_in(3'b0),            // input  [2:0]
                .gt0_txprbsforceerr_in(1'b0),       // input
                .gt0_txbufstatus_out(txBufStatus),  // output [1:0]
                .gt0_txresetdone_out(txResetDone),  // output
                .gt0_dmonitorout_out(),             // output [7:0]
                .gt0_cplllock_out(cpllLock),        // output
                .gt_qplllock(),                     // output
                .sys_reset_out(),                   // output
                .tx_out_clk(txOutClkUnbuf)          // output
            );
        end

        if (AURORA_LINK_SPEED == "8.000") begin

            wire gt_to_common_qpllreset;
            wire gt_qpllrefclklost;
            wire gt_qpllclk_quad1;
            wire gt_qpllrefclk_quad1;

            if (WITH_GT_COMMON == "true") begin
                localparam WRAPPER_SIM_GTRESET_SPEEDUP ="false";

                wire        tied_to_ground_i = 1'b0;
                wire [63:0] tied_to_ground_vec_i = 64'h0000000000000000;
                wire        tied_to_vcc_i = 1'b1;

                wire GT0_GTREFCLK0_COMMON_IN = refClkIn;
                wire GT0_QPLLLOCKDETCLK_IN = initClk;
                wire GT0_QPLLRESET_IN = gt_to_common_qpllreset;
                wire GT0_QPLLLOCK_OUT;
                wire GT0_QPLLREFCLKLOST_OUT;

                assign gt_qpllrefclklost = GT0_QPLLREFCLKLOST_OUT;

                GTXE2_COMMON #
                (
                    // Simulation attributes
                    .SIM_RESET_SPEEDUP                      (WRAPPER_SIM_GTRESET_SPEEDUP),
                    .SIM_QPLLREFCLK_SEL                     (3'b001),
                    .SIM_VERSION                            ("4.0"),


                    //----------------COMMON BLOCK---------------
                    .BIAS_CFG                               (64'h0000040000001000),
                    .COMMON_CFG                             (32'h00000000),
                    .QPLL_CFG                               (27'h06801C1),
                    .QPLL_CLKOUT_CFG                        (4'b0000),
                    .QPLL_COARSE_FREQ_OVRD                  (6'b010000),
                    .QPLL_COARSE_FREQ_OVRD_EN               (1'b0),
                    .QPLL_CP                                (10'b0000011111),
                    .QPLL_CP_MONITOR_EN                     (1'b0),
                    .QPLL_DMONITOR_SEL                      (1'b0),
                    .QPLL_FBDIV                             (10'b0011100000),
                    .QPLL_FBDIV_MONITOR_EN                  (1'b0),
                    .QPLL_FBDIV_RATIO                       (1'b1),
                    .QPLL_INIT_CFG                          (24'h000006),
                    .QPLL_LOCK_CFG                          (16'h21E8),
                    .QPLL_LPF                               (4'b1111),
                    .QPLL_REFCLK_DIV                        (1)

                    )
                gtxe2_common_i
                (
                    //--------- Common Block  - Dynamic Reconfiguration Port (DRP) -----------
                    .DRPADDR                                    (tied_to_ground_vec_i[7:0]),
                    .DRPCLK                                     (tied_to_ground_i),
                    .DRPDI                                      (tied_to_ground_vec_i[15:0]),
                    .DRPDO                                      (),
                    .DRPEN                                      (tied_to_ground_i),
                    .DRPRDY                                     (),
                    .DRPWE                                      (tied_to_ground_i),
                    //-------------------- Common Block  - Ref Clock Ports ---------------------
                    .GTGREFCLK                                  (tied_to_ground_i),
                    .GTNORTHREFCLK0                             (tied_to_ground_i),
                    .GTNORTHREFCLK1                             (tied_to_ground_i),
                    .GTREFCLK0                                  (GT0_GTREFCLK0_COMMON_IN),
                    .GTREFCLK1                                  (tied_to_ground_i),
                    .GTSOUTHREFCLK0                             (tied_to_ground_i),
                    .GTSOUTHREFCLK1                             (tied_to_ground_i),
                    //----------------------- Common Block - QPLL Ports ------------------------
                    .QPLLFBCLKLOST                              (),
                    .QPLLLOCK                                   (GT0_QPLLLOCK_OUT),
                    .QPLLLOCKDETCLK                             (GT0_QPLLLOCKDETCLK_IN),
                    .QPLLLOCKEN                                 (tied_to_vcc_i),
                    .QPLLOUTCLK                                 (gt_qpllclk_quad1),
                    .QPLLOUTREFCLK                              (gt_qpllrefclk_quad1),
                    .QPLLOUTRESET                               (tied_to_ground_i),
                    .QPLLPD                                     (tied_to_ground_i),
                    .QPLLREFCLKLOST                             (GT0_QPLLREFCLKLOST_OUT),
                    .QPLLREFCLKSEL                              (3'b001),
                    .QPLLRESET                                  (GT0_QPLLRESET_IN),
                    .QPLLRSVD1                                  (16'b0000000000000000),
                    .QPLLRSVD2                                  (5'b11111),
                    .RCALENB                                    (tied_to_vcc_i),
                    .REFCLKOUTMONITOR                           (),
                    //--------------------------- Common Block Ports ---------------------------
                    .BGBYPASSB                                  (tied_to_vcc_i),
                    .BGMONITORENB                               (tied_to_vcc_i),
                    .BGPDB                                      (tied_to_vcc_i),
                    .BGRCALOVRD                                 (5'b11111),
                    .PMARSVD                                    (8'b00000000),
                    .QPLLDMONITOR                               ()
                );

                assign qpllrefclklost_out = gt_qpllrefclklost;
                assign qpllclk_out = gt_qpllclk_quad1;
                assign qpllrefclk_out = gt_qpllrefclk_quad1;
            end

            if (WITH_GT_COMMON == "false") begin
                assign gt_qpllrefclklost = qpllrefclklost_in;
                assign gt_qpllclk_quad1 = qpllclk_in;
                assign gt_qpllrefclk_quad1 = qpllrefclk_in;
            end

            aurora64b66b_fast aurora64b66bInst (
                // TX AXI4-S Interface
                .s_axi_tx_tdata(axiTXtdata),        // input  [0:63]
                .s_axi_tx_tkeep(axiTXtkeep),        // input  [0:7]
                .s_axi_tx_tlast(axiTXtlast),        // input
                .s_axi_tx_tvalid(axiTXtvalid),      // input
                .s_axi_tx_tready(axiTXtready),      // output
                // RX AXI4-S Interface
                .m_axi_rx_tdata(axiRXtdata),        // output [0:63]
                .m_axi_rx_tkeep(axiRXtkeep),        // output [0:7]
                .m_axi_rx_tlast(axiRXtlast),        // output
                .m_axi_rx_tvalid(axiRXtvalid),      // output
                // GTX Serial I/O
                .rxp(rx_p),                         // input
                .rxn(rx_n),                         // input
                .txp(tx_p),                         // output
                .txn(tx_n),                         // output
                //GTX Reference Clock Interface
                .refclk1_in(refClk),                // input
                .hard_err(hardErr),                 // output
                .soft_err(softErr),                 // output
                // Status
                .channel_up(channelUp),             // output
                .lane_up(laneUp),                   // output
                .crc_pass_fail_n(gtCrcPass),        // output
                .crc_valid(gtCrcValid),             // output
                // System Interface
                .mmcm_not_locked(mmcmNotLocked),    // input
                .user_clk(userClkOut),              // input
                .sync_clk(syncClkOut),              // input
                .reset_pb(reset),                   // input
                .gt_rxcdrovrden_in(1'b0),           // input
                .power_down(powerDown),             // input
                .loopback(3'b0),                    // input [2:0]
                .pma_init(gtReset),                 // input
                .gt_pll_lock(gtPllLock),            // output
                .drp_clk_in(initClk),               // input
                // GT quad assignment
                .gt_qpllclk_quad1_in(gt_qpllclk_quad1), // input
                .gt_qpllrefclk_quad1_in(gt_qpllrefclk_quad1), // input
                .gt_to_common_qpllreset_out(gt_to_common_qpllreset),
                .gt_qplllock_in(initClk),
                .gt_qpllrefclklost_in(gt_qpllrefclklost),
                // GT DRP Ports
                .drpaddr_in(9'b0),                  // input  [8:0]
                .drpdi_in(16'b0),                   // input  [15:0]
                .drpen_in(1'b0),                    // input
                .drpwe_in(1'b0),                    // input
                .drpdo_out(),                       // output [15:0]
                .drprdy_out(),                      // output
                .qpll_drpaddr_in(8'b0),
                .qpll_drpdi_in(16'b0),
                .qpll_drpdo_out(),
                .qpll_drprdy_out(),
                .qpll_drpen_in(1'b0),
                .qpll_drpwe_in(1'b0),
                .init_clk(initClk),                 // input
                .link_reset_out(),                  // output
                .gt_rxusrclk_out(),                 // output
                //------------------------ RX Margin Analysis Ports ------------------------
                .gt0_eyescandataerror_out(),        // output
                .gt0_eyescanreset_in(1'b0),         // input
                .gt0_eyescantrigger_in(1'b0),       // input
                //------------------- Receive Ports - RX Equalizer Ports -------------------
                .gt0_rxcdrhold_in(1'b0),            // input
                .gt0_rxlpmhfovrden_in(1'b0),        // input
                .gt0_rxdfeagchold_in(1'b0),         // input
                .gt0_rxdfeagcovrden_in(1'b0),       // input
                .gt0_rxdfelfhold_in(1'b0),          // input
                .gt0_rxdfelpmreset_in(1'b0),        // input
                .gt0_rxlpmlfklovrden_in(1'b0),      // input
                .gt0_rxmonitorout_out(),            // output [6:0]
                .gt0_rxmonitorsel_in(2'b0),         // input  [1:0]
                .gt0_rxlpmen_in(1'b1),              // input
                .gt0_rxpmareset_in(1'b0),           // input
                .gt0_rxpcsreset_in(1'b0),           // input
                .gt0_rxbufreset_in(1'b0),           // input
                .gt0_rxprbssel_in(3'b0),            // input  [2:0]
                .gt0_rxprbserr_out(),               // output
                .gt0_rxprbscntreset_in(1'b0),       // input
                .gt0_rxresetdone_out(rxResetDone),  // output
                .gt0_rxbufstatus_out(rxBufStatus),  // output [2:0]
                //---------------------- TX Configurable Driver Ports ----------------------
                .gt0_txpostcursor_in(5'b0),         // input  [4:0]
                .gt0_txdiffctrl_in(4'b1000),        // input  [3:0]
                .gt0_txmaincursor_in(7'b0),         // input  [6:0]
                .gt0_txprecursor_in(5'b0),          // input  [4:0]
                //--------------- Transmit Ports - TX Polarity Control Ports ---------------
                .gt0_txpolarity_in(txPolarity),     // input
                .gt0_txinhibit_in(1'b0),            // input
                .gt0_txpmareset_in(txPMAreset),     // input
                .gt0_txpcsreset_in(txPCSreset),     // input
                .gt0_txprbssel_in(3'b0),            // input  [2:0]
                .gt0_txprbsforceerr_in(1'b0),       // input
                .gt0_txbufstatus_out(txBufStatus),  // output [1:0]
                .gt0_txresetdone_out(txResetDone),  // output
                .gt0_dmonitorout_out(),             // output [7:0]
                .gt0_cplllock_out(cpllLock),        // output
                .gt_qplllock(),                     // output
                .sys_reset_out(),                   // output
                .tx_out_clk(txOutClkUnbuf)          // output
            );
        end
        `endif
    end

    if (MGT_PROTOCOL == "AURORA_8B10B") begin

        axiDataDownconverter
          axiDataDownconverterInst(
            /* Input stage 64-bit */
            .sAxiStreamTdata(axiTXtdata),     // input  [63:0]
            .sAxiStreamTkeep(axiTXtkeep),     // input  [7:0]
            .sAxiStreamTuser(0),              // input  [7:0]
            .sAxiStreamTlast(axiTXtlast),     // input
            .sAxiStreamTready(axiTXtready),   // output
            .sAxiStreamTvalid(axiTXtvalid),   // input
            .sClk(userClkOut),               // input
            /* Output stage 32-bit */
            .mAxiStreamTdata(axiTXtdata32),   // output [31:0]
            .mAxiStreamTkeep(axiTXtkeep32),   // output [3:0]
            .mAxiStreamTuser(),               // output [7:0]
            .mAxiStreamTlast(axiTXtlast32),   // output
            .mAxiStreamTvalid(axiTXtvalid32), // output
            .mAxiStreamTready(axiTXtready32), // input
            .mClk(syncClkOut),                // input
            .resetN(~reset));                 // input

        axiDataUpconverter
          axiDataUpconverterInst (
            /* Input stage 32-bit */
            .sAxiStreamTdata(axiRXtdata32),      // input  [31:0]
            .sAxiStreamTlast(axiRXtlast32),      // input
            .sAxiStreamTready(axiRXtready32),    // output
            .sAxiStreamTvalid(axiRXtvalid32),    // input
            .sClk(syncClkOut),                   // input
            /* Output stage 64-bit */
            .mAxiStreamTdata(axiRXtdata),        // output [63:0]
            .mAxiStreamTkeep(axiRXtkeep),        // output [7:0]
            .mAxiStreamTlast(axiRXtlast),        // output
            .mAxiStreamTready(1'b1),             // input
            .mAxiStreamTvalid(axiRXtvalid),      // output
            .mClk(userClkOut),                  // input
            .resetN(~reset));                    // input

        `ifndef SIMULATE
        aurora8b10b aurora8b10b_inst (
            // AXI axiTx Interface
            .s_axi_tx_tdata(axiTXtdata32),       // input   [0:31]
            .s_axi_tx_tkeep(axiTXtkeep32),       // input   [0:3]
            .s_axi_tx_tvalid(axiTXtvalid32),     // input
            .s_axi_tx_tlast(axiTXtlast32),       // input
            .s_axi_tx_tready(axiTXtready32),     // output
            // AXI RX Interface
            .m_axi_rx_tdata(axiRXtdata32),       // output  [0:31]
            .m_axi_rx_tkeep(axiRXtkeep32),       // output  [0:3]
            .m_axi_rx_tvalid(axiRXtvalid32),     // output
            .m_axi_rx_tlast(axiRXtlast32),       // output
            // GT Serial I/O
            .rxp(rx_p),                        // input
            .rxn(rx_n),                        // input
            .txp(tx_p),                        // output
            .txn(tx_n),                        // output
            // GT Reference Clock Interface
            .gt_refclk1(refClk),               // input
            // Error Detection Interface
            .frame_err(),                      // output
            .hard_err(hardErr),                // output
            .soft_err(softErr),                // output
            // Status
            .lane_up(laneUp),                  // output
            .channel_up(channelUp),            // output
            // CRC output status signals
            .crc_pass_fail_n(gtCrcPass),       // output
            .crc_valid(gtCrcValid),            // output
            // System Interface
            .user_clk(syncClkOut),             // input
            .sync_clk(syncClkOut),             // input
            .gt_reset(gtReset),                // input
            .reset(reset),                     // input
            .sys_reset_out(),                  // output

            .power_down(powerDown),            // input
            .loopback(3'b0),                   // input   [2:0]
            .tx_lock(),                        // output

            .init_clk_in(initClk),             // input
            .tx_resetdone_out(txResetDone),    // output
            .rx_resetdone_out(rxResetDone),    // output
            .link_reset_out(),                 // output
            // DRP Ports
            .drpclk_in(initClk),               // input
            .drpaddr_in(9'b0),                 // input   [8:0]
            .drpen_in(1'b0),                   // input
            .drpdi_in(16'b0),                  // input   [15:0]
            .drprdy_out(),                     // output
            .drpdo_out(),                      // output  [15:0]
            .drpwe_in(1'b0),                   // input
            .gt0_cplllock_out(cpllLock),       // output
            // ---------- TX Configurable Driver Ports ---------------------------------
            .gt0_txpostcursor_in(5'b0),        // input   [4:0]
            .gt0_txprecursor_in(5'b0),         // input   [4:0]
            // ---------- Transmit Ports - TX 8B/10B Encoder Ports ---------------------
            .gt0_txchardispmode_in(4'b0),      // input   [3:0]
            .gt0_txchardispval_in(4'b0),       // input   [3:0]
            .gt0_txmaincursor_in(7'b0),        // input   [6:0]
            .gt0_tx_buf_err_out(),             // output
            .gt0_txdiffctrl_in(4'b0),          // input   [3:0]
            // ---------- Transmit Ports - TX Polarity Control Ports -------------------
            .gt0_txpolarity_in(txPolarity),    // input
            // ---------- Transmit Ports - Pattern Generator Ports ---------------------
            .gt0_txprbsforceerr_in(1'b0),      // input
            .gt0_txprbssel_in(3'b0),           // input   [2:0]
            // ---------- Transmit Ports - TX Data Path interface ----------------------
            .gt0_txpcsreset_in(txPCSreset),    // input
            .gt0_txinhibit_in(1'b0),           // input
            .gt0_txpmareset_in(txPMAreset),    // input
            .gt0_txresetdone_out(),            // output
            .gt0_txbufstatus_out(txBufStatus), // output  [1:0]

            .gt0_rxresetdone_out(),            // output
            .gt0_rxbufstatus_out(rxBufStatus), // output  [2:0]
            // ---------- RX Margin Analysis Ports -------------------------------------
            .gt0_eyescanreset_in(1'b0),        // input
            .gt0_eyescandataerror_out(),       // output
            .gt0_eyescantrigger_in(1'b0),      // input
            .gt0_rxdfelpmreset_in(1'b0),       // input
            .gt0_rxlpmen_in(1'b1),             // input
            .gt0_rxcdrovrden_in(1'b0),         // input
            .gt0_rxmonitorout_out(),           // output  [6:0]
            .gt0_rxmonitorsel_in(2'b0),        // input   [1:0]
            .gt0_rxcdrhold_in(1'b0),           // input
            .gt0_rxbyteisaligned_out(),        // output
            .gt0_rx_realign_out(),             // output
            .gt0_rx_buf_err_out(),             // output
            .gt0_rxcommadet_out(),             // output
            // ---------- Receive Ports - Pattern Checker Ports ------------------------
            .gt0_rxprbserr_out(),              // output
            .gt0_rxprbssel_in(3'b0),           // input   [2:0]
            // ---------- Receive Ports - Pattern Checker ports ------------------------
            .gt0_rxprbscntreset_in(1'b0),      // input
            // ---------- Receive Ports - RX Data Path interface -----------------------
            .gt0_rxpcsreset_in(1'b0),          // input
            .gt0_rxpmareset_in(1'b0),          // input
            .gt0_dmonitorout_out(),            // output  [7:0]
            // ---------- Receive Ports - RX Elastic Buffer and Phase Alignment Ports --
            .gt0_rxbufreset_in(1'b0),              // input
            .gt0_rx_disp_err_out(),            // output  [3:0]
            .gt0_rx_not_in_table_out(),        // output  [3:0]
            // ____________________________ COMMON PORTS _______________________________
            .gt0_qplllock_in(1'b0),            // input
            .gt0_qpllrefclklost_in(1'b0),      // input
            .gt0_qpllreset_out(),              // output
            .gt_qpllclk_quad1_in(1'b0),        // input
            .gt_qpllrefclk_quad1_in(1'b0),     // input
            .tx_out_clk(txOutClkUnbuf),        // output
            .pll_not_locked()                  // input
         );
        `endif // `ifndef SIMULATE
    end
end

if (FPGA_FAMILY == "ultrascaleplus") begin
    assign initClk = initClkIn;

    localparam integer P_FREQ_RATIO_SOURCE_TO_USRCLK  = 1;
    localparam integer P_USRCLK_INT_DIV  = P_FREQ_RATIO_SOURCE_TO_USRCLK - 1;
    localparam   [2:0] P_USRCLK_DIV      = P_USRCLK_INT_DIV[2:0];
    BUFG_GT bufg_gt_usrclk_inst (
        .CE      (1'b1),
        .CEMASK  (1'b1),
        .CLR     (txOutClkClrUnbuf),
        .CLRMASK (1'b1),
        .DIV     (P_USRCLK_DIV),
        .I       (txOutClkUnbuf),
        .O       (txOutClk)
    );

    if (MGT_PROTOCOL == "AURORA_64B66B") begin

        // Unused if AURORA 64b66b
        assign axiTXtdata32 = 0;
        assign axiTXtkeep32 = 0;
        assign axiTXtvalid32 = 0;
        assign axiTXtlast32 = 0;
        assign axiTXtready32 = 0;
        assign axiRXtdata32 = 0;
        assign axiRXtkeep32 = 0;
        assign axiRXtvalid32 = 0;
        assign axiRXtlast32 = 0;
        assign axiRXtready32 = 0;

        `ifndef SIMULATE

        if (AURORA_LINK_SPEED == "3.125") begin
            aurora64b66b aurora64b66bInst (
                // TX AXI4-S Interface
                .s_axi_tx_tdata(axiTXtdata),        // input  [0:63]
                .s_axi_tx_tkeep(axiTXtkeep),        // input  [0:7]
                .s_axi_tx_tlast(axiTXtlast),        // input
                .s_axi_tx_tvalid(axiTXtvalid),      // input
                .s_axi_tx_tready(axiTXtready),      // output
                // RX AXI4-S Interface
                .m_axi_rx_tdata(axiRXtdata),        // output [0:63]
                .m_axi_rx_tkeep(axiRXtkeep),        // output [0:7]
                .m_axi_rx_tlast(axiRXtlast),        // output
                .m_axi_rx_tvalid(axiRXtvalid),      // output
                // GTX Serial I/O
                .rxp(rx_p),                         // input
                .rxn(rx_n),                         // input
                .txp(tx_p),                         // output
                .txn(tx_n),                         // output
                //GTX Reference Clock Interface
                .refclk1_in(refClk),                // input
                .hard_err(hardErr),                 // output
                .soft_err(softErr),                 // output
                // Status
                .channel_up(channelUp),             // output
                .lane_up(laneUp),                   // output
                .crc_pass_fail_n(gtCrcPass),        // output
                .crc_valid(gtCrcValid),             // output
                // System Interface
                .mmcm_not_locked(mmcmNotLocked),    // input
                .user_clk(userClkOut),              // input
                .sync_clk(syncClkOut),              // input
                .reset_pb(reset),                   // input
                .gt_rxcdrovrden_in(1'b0),           // input
                .power_down(powerDown),             // input
                .loopback(3'b0),                    // input [2:0]
                .pma_init(gtReset),                 // input
                // GT DRP Ports
                .gt0_drpaddr(10'b0),                // input  [9:0]
                .gt0_drpdi(16'b0),                  // input  [15:0]
                .gt0_drpen(1'b0),                   // input
                .gt0_drpwe(1'b0),                   // input
                .gt0_drpdo(),                       // output [15:0]
                .gt0_drprdy(),                      // output
                .init_clk(initClk),                 // input
                .link_reset_out(),                  // output
                .gt_rxusrclk_out(),                 // output
                //------------------------ RX Margin Analysis Ports ------------------------
                .gt_eyescandataerror(),             // output
                .gt_eyescanreset(1'b0),             // input
                .gt_eyescantrigger(1'b0),           // input
                //------------------- Receive Ports - RX Equalizer Ports -------------------
                .gt_rxcdrhold(1'b0),                // input  [0:0]
                .gt_rxdfelpmreset(1'b0),            // input  [0:0]
                .gt_rxlpmen(1'b1),                  // input  [0:0]
                .gt_rxpmareset(1'b0),               // input  [0:0]
                .gt_rxpcsreset(1'b0),               // input  [0:0]
                .gt_rxrate(3'b0),                   // input  [2:0]
                .gt_rxbufreset(1'b0),               // input  [0:0]
                .gt_rxpmaresetdone(),               // output [0:0]
                .gt_rxprbssel(4'b0),                // input  [3:0]
                .gt_rxprbscntreset(1'b0),           // input  [0:0]
                .gt_rxprbserr(),                    // output [0:0]
                .gt_rxresetdone(rxResetDone),       // output [0:0]
                .gt_rxbufstatus(rxBufStatus),       // output [2:0]
                //---------------------- TX Configurable Driver Ports ----------------------
                .gt_txpostcursor(5'b0),             // input  [4:0]
                .gt_txdiffctrl(5'b11000),           // input  [4:0]
                .gt_txprecursor(5'b0),              // input  [4:0]
                //--------------- Transmit Ports - TX Polarity Control Ports ---------------
                .gt_txpolarity(txPolarity),         // input
                .gt_txinhibit(1'b0),                // input
                .gt_txpmareset(txPMAreset),         // input
                .gt_txpcsreset(txPCSreset),         // input
                .gt_txprbssel(4'b0),                // input  [3:0]
                .gt_txprbsforceerr(1'b0),           // input
                .gt_txbufstatus(txBufStatus),       // output [1:0]
                .gt_txresetdone(txResetDone),       // output
                .gt_pcsrsvdin(16'b0),               // input  [15:0]
                .gt_dmonitorout(),                  // output [15:0]
                .gt_cplllock(cpllLock),             // output
                .gt_qplllock(),                     // output
                .gt_powergood(),                    // output [0:0]
                .gt_pll_lock(gtPllLock),            // output
                .bufg_gt_clr_out(txOutClkClrUnbuf), // output
                .sys_reset_out(),                   // output
                .tx_out_clk(txOutClkUnbuf)          // output
            );
        end

        if (AURORA_LINK_SPEED == "8.000") begin
            aurora64b66b_fast aurora64b66bInst (
                // TX AXI4-S Interface
                .s_axi_tx_tdata(axiTXtdata),        // input  [0:63]
                .s_axi_tx_tkeep(axiTXtkeep),        // input  [0:7]
                .s_axi_tx_tlast(axiTXtlast),        // input
                .s_axi_tx_tvalid(axiTXtvalid),      // input
                .s_axi_tx_tready(axiTXtready),      // output
                // RX AXI4-S Interface
                .m_axi_rx_tdata(axiRXtdata),        // output [0:63]
                .m_axi_rx_tkeep(axiRXtkeep),        // output [0:7]
                .m_axi_rx_tlast(axiRXtlast),        // output
                .m_axi_rx_tvalid(axiRXtvalid),      // output
                // GTX Serial I/O
                .rxp(rx_p),                         // input
                .rxn(rx_n),                         // input
                .txp(tx_p),                         // output
                .txn(tx_n),                         // output
                //GTX Reference Clock Interface
                .refclk1_in(refClk),                // input
                .hard_err(hardErr),                 // output
                .soft_err(softErr),                 // output
                // Status
                .channel_up(channelUp),             // output
                .lane_up(laneUp),                   // output
                .crc_pass_fail_n(gtCrcPass),        // output
                .crc_valid(gtCrcValid),             // output
                // System Interface
                .mmcm_not_locked(mmcmNotLocked),    // input
                .user_clk(userClkOut),              // input
                .sync_clk(syncClkOut),              // input
                .reset_pb(reset),                   // input
                .gt_rxcdrovrden_in(1'b0),           // input
                .power_down(powerDown),             // input
                .loopback(3'b0),                    // input [2:0]
                .pma_init(gtReset),                 // input
                // GT DRP Ports
                .gt0_drpaddr(10'b0),                // input  [9:0]
                .gt0_drpdi(16'b0),                  // input  [15:0]
                .gt0_drpen(1'b0),                   // input
                .gt0_drpwe(1'b0),                   // input
                .gt0_drpdo(),                       // output [15:0]
                .gt0_drprdy(),                      // output
                .init_clk(initClk),                 // input
                .link_reset_out(),                  // output
                .gt_rxusrclk_out(),                 // output
                //------------------------ RX Margin Analysis Ports ------------------------
                .gt_eyescandataerror(),             // output
                .gt_eyescanreset(1'b0),             // input
                .gt_eyescantrigger(1'b0),           // input
                //------------------- Receive Ports - RX Equalizer Ports -------------------
                .gt_rxcdrhold(1'b0),                // input  [0:0]
                .gt_rxdfelpmreset(1'b0),            // input  [0:0]
                .gt_rxlpmen(1'b1),                  // input  [0:0]
                .gt_rxpmareset(1'b0),               // input  [0:0]
                .gt_rxpcsreset(1'b0),               // input  [0:0]
                .gt_rxrate(3'b0),                   // input  [2:0]
                .gt_rxbufreset(1'b0),               // input  [0:0]
                .gt_rxpmaresetdone(),               // output [0:0]
                .gt_rxprbssel(4'b0),                // input  [3:0]
                .gt_rxprbscntreset(1'b0),           // input  [0:0]
                .gt_rxprbserr(),                    // output [0:0]
                .gt_rxresetdone(rxResetDone),       // output [0:0]
                .gt_rxbufstatus(rxBufStatus),       // output [2:0]
                //---------------------- TX Configurable Driver Ports ----------------------
                .gt_txpostcursor(5'b0),             // input  [4:0]
                .gt_txdiffctrl(5'b11000),           // input  [4:0]
                .gt_txprecursor(5'b0),              // input  [4:0]
                //--------------- Transmit Ports - TX Polarity Control Ports ---------------
                .gt_txpolarity(txPolarity),         // input
                .gt_txinhibit(1'b0),                // input
                .gt_txpmareset(txPMAreset),         // input
                .gt_txpcsreset(txPCSreset),         // input
                .gt_txprbssel(4'b0),                // input  [3:0]
                .gt_txprbsforceerr(1'b0),           // input
                .gt_txbufstatus(txBufStatus),       // output [1:0]
                .gt_txresetdone(txResetDone),       // output
                .gt_pcsrsvdin(16'b0),               // input  [15:0]
                .gt_dmonitorout(),                  // output [15:0]
                .gt_cplllock(cpllLock),             // output
                .gt_qplllock(),                     // output
                .gt_powergood(),                    // output [0:0]
                .gt_pll_lock(gtPllLock),            // output
                .bufg_gt_clr_out(txOutClkClrUnbuf), // output
                .sys_reset_out(),                   // output
                .tx_out_clk(txOutClkUnbuf)          // output
            );
        end
        `endif

    end

    if (MGT_PROTOCOL == "AURORA_8B10B") begin
        MGT_PROTOCOL_AURORA_8b10b_not_supported_for_ultrascaleplus error();
    end
end
endgenerate

endmodule
