`ifndef PCIE_PHY_EP_DRIVER_BFM_INCLUDED_
`define PCIE_PHY_EP_DRIVER_BFM_INCLUDED_

//-------------------------------------------------------
// Importing global package
//-------------------------------------------------------
import pcie_phy_pkg::*;
import pcie_phy_ep_pkg::*;

interface pcie_phy_ep_driver_bfm(input  logic pclk,
                                  input  logic preset_n,
                                  output logic [PCIE_MAX_LANES-1:0] TX_P,
                                  output logic [PCIE_MAX_LANES-1:0] TX_N,
                                  input  logic [PCIE_MAX_LANES-1:0] RX_P,
                                  input  logic [PCIE_MAX_LANES-1:0] RX_N
                                 );

  //-------------------------------------------------------
  // Importing UVM Package
  //-------------------------------------------------------
  import uvm_pkg::*;

  string name = "PCIE_PHY_EP_DRIVER_BFM";


  //EP configuration 
  pcie_phy_ep_agent_config ep_agent_cfg_h;

  initial begin
    `uvm_info(name, $sformatf(name), UVM_LOW)
  end


  clocking epCb @(posedge pclk);
    default input #1step output #0;
    output TX_P, TX_N;
    input  RX_P, RX_N, preset_n;
  endclocking

  // Local TX-side variable
  //-------------------------------------------------------
  pcie_gen_e   current_speed;
  data_transfer_mode_e transfer_mode;
  bit        directed_speed_change;
  pcie_gen_e current_rate;
  bit        changed_speed_recovery;
  bit        successful_speed_negotiation;

  // Recovery state (mirrors RC driver BFM)
  bit                  equalization_done_this_speed;
  bit [7:0]            negotiated_tx_preset;
  recovery_substate_e  current_recovery_substate;
  bit                  rcvrlock_saw_link_lane_match;
  bit [7:0]    configured_link_number;
  bit [7:0]    configured_lane_number [0:PCIE_MAX_LANES-1];
  int unsigned ts1_tx_count;
  int unsigned ts2_tx_count_complete;
  int unsigned idle_tx_count;

  //Each active lane's OWN running disparity for its 8b/10b encoder (TX side) - a
  //per-lane property, tracked independently from the RX-side disparity below.
  running_disparity_e lane_disparity [0:PCIE_MAX_LANES-1];

  //Each active lane's OWN running disparity for its 8b/10b DECODER (RX side).
  //Real 8b/10b receivers track RX disparity independently from TX disparity.
  running_disparity_e rx_lane_disparity [0:PCIE_MAX_LANES-1];

  // Independent Gen3-Gen5 scrambler/descrambler state per lane.
  bit [22:0] tx_128b130b_lfsr [0:PCIE_MAX_LANES-1];
  bit [22:0] rx_128b130b_lfsr [0:PCIE_MAX_LANES-1];

  // symbol alignment, once found, stays valid until reset() - same as RC's side
  bit symbol_lock_acquired;

  // counts back-to-back bad decodes - forces a re-lock, same as RC's side
  int unsigned consec_invalid_rx_count;
  localparam int unsigned MAX_CONSEC_INVALID_RX = 3;

  //-------------------------------------------------------
  // Task: wait_for_reset
  //-------------------------------------------------------
  task wait_for_reset();
    @(negedge preset_n);
    `uvm_info(name, "SYSTEM RESET DETECTED", UVM_HIGH)
    default_values();
    @(posedge preset_n);
    `uvm_info(name, "SYSTEM RESET DEACTIVATED", UVM_HIGH)
  endtask : wait_for_reset

  //-------------------------------------------------------
  // Task: default_values
  //-------------------------------------------------------
  task default_values();
    epCb.TX_P           <= '0;
    epCb.TX_N           <= '0;
    foreach (configured_lane_number[l]) configured_lane_number[l] = PAD_SYMBOL;
    foreach (lane_disparity[l])    lane_disparity[l]    = ep_agent_cfg_h.initial_disparity;
    foreach (rx_lane_disparity[l]) rx_lane_disparity[l] = ep_agent_cfg_h.initial_disparity;
    configured_link_number = PAD_SYMBOL;
    current_speed          = GEN1;
    ts1_tx_count             = 0;
    ts2_tx_count_complete    = 0;
    idle_tx_count            = 0;
    symbol_lock_acquired     = 1'b0;
    consec_invalid_rx_count  = 0;
    equalization_done_this_speed = 1'b0;
    negotiated_tx_preset         = 8'h00;
    current_recovery_substate    = RECOVERY_RCVR_LOCK;
    rcvrlock_saw_link_lane_match = 1'b0;
    ep_ready_polling_config   = 1'b0;
    ep_ready_linkwidth_start  = 1'b0;
    ep_ready_linkwidth_accept = 1'b0;
    ep_ready_lanenum_wait     = 1'b0;
    ep_ready_lanenum_accept   = 1'b0;
    ep_ready_complete         = 1'b0;
    ep_ready_idle             = 1'b0;
  endtask : default_values

  // Function: encode_8b10b_symbol - is_k_code picks K-code vs D-code lookup
  //-------------------------------------------------------
  function automatic bit [9:0] encode_8b10b_symbol(input bit [7:0] byte_val,
                                                     input bit is_k_code,
                                                     input running_disparity_e cur_rd);
    if (is_k_code) begin
      case (byte_val)
        COM_SYMBOL: encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_COM_N : K_COM_P;
        PAD_SYMBOL: encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_PAD_N : K_PAD_P;
        SKP_SYMBOL: encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_SKP_N : K_SKP_P;
        STP_TOKEN:  encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_STP_N : K_STP_P;
        SDP_TOKEN:  encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_SDP_N : K_SDP_P;
        END_TOKEN:  encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_END_N : K_END_P;
        EDB_TOKEN:  encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_EDB_N : K_EDB_P;
        EIE_SYM:    encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_EIE_N : K_EIE_P;
        default:    encode_8b10b_symbol = (cur_rd == RD_MINUS) ? D_NEG_DISP[byte_val]
                                                                 : D_POS_DISP[byte_val];
      endcase
    end
    else begin
      encode_8b10b_symbol = (cur_rd == RD_MINUS) ? D_NEG_DISP[byte_val] : D_POS_DISP[byte_val];
    end
  endfunction : encode_8b10b_symbol

  // Function: decode_8b10b_symbol - inverse of the encoder. Checks K-codes
  // first, then falls back to a reverse D-code lookup. valid=0 means it's not
  // a legal 8b/10b symbol at all (doesn't check running-disparity errors)
  function automatic void decode_8b10b_symbol(input  bit [9:0] encoded_symbol,
                                               input  running_disparity_e cur_rd,
                                               output bit [7:0] byte_val,
                                               output bit       is_k_code,
                                               output bit       valid);
    valid     = 1'b1;
    is_k_code = 1'b0;

    if (encoded_symbol inside {K_COM_P, K_COM_N}) begin
      byte_val = COM_SYMBOL; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_PAD_P, K_PAD_N}) begin
      byte_val = PAD_SYMBOL; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_SKP_P, K_SKP_N}) begin
      byte_val = SKP_SYMBOL; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_STP_P, K_STP_N}) begin
      byte_val = STP_TOKEN; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_SDP_P, K_SDP_N}) begin
      byte_val = SDP_TOKEN; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_END_P, K_END_N}) begin
      byte_val = END_TOKEN; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_EDB_P, K_EDB_N}) begin
      byte_val = EDB_TOKEN; is_k_code = 1'b1;
    end
    else if (encoded_symbol inside {K_EIE_P, K_EIE_N}) begin
      byte_val = EIE_SYM; is_k_code = 1'b1;
    end
    else begin
      bit found;
      found = 1'b0;
      for (int b = 0; b < 256; b++) begin
        if (D_POS_DISP[b] == encoded_symbol || D_NEG_DISP[b] == encoded_symbol) begin
          byte_val = b[7:0];
          found    = 1'b1;
        end
      end
      if (!found) begin
        byte_val = '0;
        valid    = 1'b0;
      end
    end
  endfunction : decode_8b10b_symbol

  // standard 8b/10b disparity rule: more 1s -> RD_PLUS, more 0s -> RD_MINUS,
  // balanced (5/5) -> carries over unchanged
  function automatic running_disparity_e next_running_disparity(input bit [9:0] encoded_symbol,
                                                                  input running_disparity_e cur_rd);
    int ones;
    ones = 0;
    for (int i = 0; i < 10; i++) begin
      if (encoded_symbol[i]) ones++;
    end
    if (ones > 5)      next_running_disparity = RD_PLUS;
    else if (ones < 5) next_running_disparity = RD_MINUS;
    else               next_running_disparity = cur_rd;
  endfunction : next_running_disparity

  // builds the 16-symbol TS content - encoding happens in drive_ts below
  task automatic build_ts_bytes(input os_type_e   ts_id,
                                 input bit [7:0]   link_no,
                                 input bit [7:0]   lane_no,
                                 input bit         speed_change_req,
                                 input bit         autonomous_change,
                                 input bit [1:0]   elbc,
                                 input bit         no_scrambling,
                                 input bit         loopback,
                                 input bit         disable_link,
                                 input bit         hot_reset,
                                 output ts_ordered_set_bytes_t bytes);
    sym4_data_rate_t     sym4;
    sym5_training_ctrl_t sym5;
    bit [7:0]            id_byte;

    sym4.speed_change        = speed_change_req;
    sym4.autonomous_change   = autonomous_change;
    sym4.speed_32gts         = (pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed) >= GEN5);
    sym4.speed_16gts         = (pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed) >= GEN4);
    sym4.speed_8gts          = (pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed) >= GEN3);
    sym4.speed_5gts          = (pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed) >= GEN2);
    sym4.speed_2p5gts        = 1'b1;
    sym4.flit_mode_supported = ep_agent_cfg_h.flit_mode_capable;

    sym5.reserved_7    = 1'b0;
    sym5.elbc_hi       = elbc[1];
    sym5.elbc_lo       = elbc[0];
    sym5.no_scrambling = no_scrambling;
    sym5.reserved_3    = 1'b0;
    sym5.loopback      = loopback;
    sym5.disable_link  = disable_link;
    sym5.hot_reset     = hot_reset;

    id_byte = (ts_id == OS_TS2) ? TS2_ID_BYTE : TS1_ID_BYTE;

    bytes.sym0_com           = COM_SYMBOL;
    bytes.sym1_link_number   = link_no;
    bytes.sym2_lane_number   = lane_no;
    bytes.sym3_n_fts         = ep_agent_cfg_h.ntfs;
    bytes.sym4_data_rate_id  = sym4;
    bytes.sym5_training_ctrl = sym5;
    foreach (bytes.sym6_15_identifier[i]) begin
      bytes.sym6_15_identifier[i] = id_byte;
    end
  endtask : build_ts_bytes

  // builds one TS, encodes each of its 16 symbols per lane, and serializes
  // the result bit-by-bit across all active lanes
  task automatic drive_ts(input os_type_e ts_id, input bit [7:0] link_no, input bit [7:0] lane_no,
                           input bit speed_change_req,
                           input bit autonomous_change,
                           input bit [1:0] elbc,
                           input bit no_scrambling,
                           input bit loopback,
                           input bit disable_link,
                           input bit hot_reset,
                           input bit lane_no_per_lane);
    ts_ordered_set_bytes_t bytes;
    bit [7:0] sym_array   [0:TS_OS_LENGTH-1];
    bit       is_k_array  [0:TS_OS_LENGTH-1];
    bit [9:0] encoded     [0:PCIE_MAX_LANES-1];

    build_ts_bytes(ts_id, link_no, lane_no, speed_change_req, autonomous_change, elbc,
                    no_scrambling, loopback, disable_link, hot_reset, bytes);

    sym_array[0] = bytes.sym0_com;           is_k_array[0] = 1'b1; //COM is the only K-code
    sym_array[1] = bytes.sym1_link_number;   is_k_array[1] = 1'b0;
    //sym_array[2]/is_k_array[2] unused - symbol 2 (lane number) is built per-lane below
    sym_array[3] = bytes.sym3_n_fts;         is_k_array[3] = 1'b0;
    sym_array[4] = bytes.sym4_data_rate_id;  is_k_array[4] = 1'b0;
    sym_array[5] = bytes.sym5_training_ctrl; is_k_array[5] = 1'b0;
    for (int i = 0; i < 10; i++) begin
      sym_array[6+i] = bytes.sym6_15_identifier[i];
      is_k_array[6+i] = 1'b0; //TS1/TS2 identifier bytes are D-codes, not K-codes
    end

    for (int s = 0; s < TS_OS_LENGTH; s++) begin
      //Encode this symbol-time ONCE per lane (own byte for s==2, own running disparity),
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
        bit [7:0] this_byte;
        this_byte = (s == 2) ? (lane_no_per_lane ? configured_lane_number[l] : lane_no)
                              : sym_array[s];
        encoded[l] = encode_8b10b_symbol(this_byte, is_k_array[s], lane_disparity[l]);
        lane_disparity[l] = next_running_disparity(encoded[l], lane_disparity[l]);
      end

      //Serialize this symbol-time's 10 bits across all active lanes, bit-aligned: every
      //lane's bit b goes out on the same clock edge. 
      for (int b = 0; b < 10; b++) begin
        logic [PCIE_MAX_LANES-1:0] tx_p_bits, tx_n_bits;
        @(epCb);
        tx_p_bits = '0;
        tx_n_bits = '0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
          if (encoded[l][b]) begin
            tx_p_bits[l] = 1'b1;
            tx_n_bits[l] = 1'b0;
          end
          else begin
            tx_p_bits[l] = 1'b0;
            tx_n_bits[l] = 1'b1;
          end
        end
        epCb.TX_P <= tx_p_bits;
        epCb.TX_N <= tx_n_bits;
      end
    end
  endtask : drive_ts

  // RX mirror of drive_ts - samples 160 edges (16 symbols x 10 bits), decodes
  // each per lane. Lane Number is genuinely per-lane so it's returned via
  // rx_lane_number[]; lane 0 is authoritative for everything else.
  //-------------------------------------------------------
  // Task: acquire_symbol_lock - searches for a real COM to find symbol
  // boundaries, same as RC's side
  //-------------------------------------------------------
  task automatic acquire_symbol_lock(output bit [9:0] locked_code [0:PCIE_MAX_LANES-1],
                                      output bit       found);
    bit [9:0]    window [0:PCIE_MAX_LANES-1];
    int unsigned edges_searched;

    //Bounded search - mirrors pcie_phy_rc_driver_bfm's identical fix. See that file's
    //version for the full design rationale.
    localparam int unsigned MAX_LOCK_SEARCH_EDGES = 2000;

    foreach (window[l]) window[l] = '0;
    found          = 1'b0;
    edges_searched = 0;

    while (edges_searched < MAX_LOCK_SEARCH_EDGES) begin
      @(epCb);
      edges_searched++;
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
        window[l] = {epCb.RX_P[l], window[l][9:1]};

      if (window[0] inside {K_COM_P, K_COM_N}) begin
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
          locked_code[l] = window[l];
          if (window[l] == K_COM_N)      rx_lane_disparity[l] = RD_MINUS;
          else if (window[l] == K_COM_P) rx_lane_disparity[l] = RD_PLUS;
        end
        symbol_lock_acquired = 1'b1;
        found = 1'b1;
        `uvm_info(name, "Symbol lock acquired (real COM found on lane 0)", UVM_MEDIUM)
        return;
      end
    end

    `uvm_warning(name, $sformatf("acquire_symbol_lock: no COM found within %0d edges - giving up this attempt",
                                  MAX_LOCK_SEARCH_EDGES))
  endtask : acquire_symbol_lock

  // same idea as acquire_symbol_lock, but for Idle phases - mirrors RC's
  // identical task and rationale
  task automatic acquire_idle_symbol_lock(output bit [9:0] locked_code [0:PCIE_MAX_LANES-1],
                                           output bit       found);
    bit [9:0]    window [0:PCIE_MAX_LANES-1];
    int unsigned edges_searched;
    localparam int unsigned MAX_LOCK_SEARCH_EDGES = 2000;

    foreach (window[l]) window[l] = '0;
    found          = 1'b0;
    edges_searched = 0;

    while (edges_searched < MAX_LOCK_SEARCH_EDGES) begin
      @(epCb);
      edges_searched++;
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
        window[l] = {epCb.RX_P[l], window[l][9:1]};

      if (window[0] == D_NEG_DISP[IDLE_SYMBOL] || window[0] == D_POS_DISP[IDLE_SYMBOL]) begin
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
          locked_code[l] = window[l];
          if (window[l] == D_NEG_DISP[IDLE_SYMBOL])      rx_lane_disparity[l] = RD_MINUS;
          else if (window[l] == D_POS_DISP[IDLE_SYMBOL]) rx_lane_disparity[l] = RD_PLUS;
        end
        symbol_lock_acquired = 1'b1;
        found = 1'b1;
        `uvm_info(name, "Symbol lock acquired (Idle pattern found on lane 0)", UVM_MEDIUM)
        return;
      end
    end

    `uvm_warning(name, $sformatf("acquire_idle_symbol_lock: no Idle pattern found within %0d edges - giving up this attempt",
                                  MAX_LOCK_SEARCH_EDGES))
  endtask : acquire_idle_symbol_lock

  // waits for the partner's ready flag without killing our own TX loop, so both
  // sides stay on matching content until they're both ready to move on
  task automatic wait_for_partner_ready(ref bit partner_flag, input time max_wait_time,
                                         output bit success);
    time start_time;
    start_time = $time;
    success = 1'b0;
    while (($time - start_time) < max_wait_time) begin
      if (partner_flag) begin
        success = 1'b1;
        return;
      end
      @(epCb);
    end
  endtask : wait_for_partner_ready

  task automatic receive_ts(output ts_ordered_set_bytes_t bytes,
                             output bit [7:0]              rx_lane_number [0:PCIE_MAX_LANES-1],
                             output bit                    valid);
    bit [7:0] sym_array  [0:TS_OS_LENGTH-1];
    bit       is_k_array [0:TS_OS_LENGTH-1];
    int       start_symbol;

    valid = 1'b1;
    start_symbol = 0;

    if (!symbol_lock_acquired) begin
      bit [9:0] locked_code [0:PCIE_MAX_LANES-1];
      bit       lock_found;
      acquire_symbol_lock(locked_code, lock_found);

      if (!lock_found) begin
        valid = 1'b0;
        foreach (rx_lane_number[l]) rx_lane_number[l] = PAD_SYMBOL;
        bytes = '0;
        return;
      end

      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
        bit [7:0] decoded_byte;
        bit       decoded_is_k;
        bit       decoded_valid;

        decode_8b10b_symbol(locked_code[l], rx_lane_disparity[l],
                             decoded_byte, decoded_is_k, decoded_valid);
        rx_lane_disparity[l] = next_running_disparity(locked_code[l], rx_lane_disparity[l]);
        if (!decoded_valid) valid = 1'b0;

        if (l == 0) begin
          sym_array[0]  = decoded_byte;
          is_k_array[0] = decoded_is_k;
        end
      end
      start_symbol = 1;
    end

    for (int s = start_symbol; s < TS_OS_LENGTH; s++) begin
      bit [9:0] rx_encoded [0:PCIE_MAX_LANES-1];

      //Sample this symbol-time's 10 bits across all active lanes, bit-aligned
      for (int b = 0; b < 10; b++) begin
        @(epCb);
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          rx_encoded[l][b] = epCb.RX_P[l];
      end

      //Decode this symbol-time ONCE per lane (own RX running disparity)
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
        bit [7:0] decoded_byte;
        bit       decoded_is_k;
        bit       decoded_valid;

        decode_8b10b_symbol(rx_encoded[l], rx_lane_disparity[l],
                             decoded_byte, decoded_is_k, decoded_valid);
        rx_lane_disparity[l] = next_running_disparity(rx_encoded[l], rx_lane_disparity[l]);
        if (!decoded_valid) valid = 1'b0;

        if (s == 2) begin
          rx_lane_number[l] = decoded_byte; //genuinely per-lane
        end
        else if (l == 0) begin
          sym_array[s]  = decoded_byte;     //lane-uniform symbols - lane 0 is authoritative
          is_k_array[s] = decoded_is_k;
        end
      end
    end

    bytes.sym0_com           = sym_array[0];
    bytes.sym1_link_number   = sym_array[1];
    bytes.sym2_lane_number   = rx_lane_number[0]; //representative value; see rx_lane_number[] for full per-lane detail
    bytes.sym3_n_fts         = sym_array[3];
    bytes.sym4_data_rate_id  = sym4_data_rate_t'(sym_array[4]);
    bytes.sym5_training_ctrl = sym5_training_ctrl_t'(sym_array[5]);
    for (int i = 0; i < 10; i++) bytes.sym6_15_identifier[i] = sym_array[6+i];

    if (sym_array[0] != COM_SYMBOL || !is_k_array[0]) valid = 1'b0; //must start with COM

    //Self-healing: mirrors pcie_phy_rc_driver_bfm's identical mechanism.
    if (!valid) begin
      consec_invalid_rx_count++;
      if (consec_invalid_rx_count >= MAX_CONSEC_INVALID_RX) begin
        `uvm_warning(name, $sformatf("%0d consecutive invalid receptions - forcing symbol re-lock",
                                      consec_invalid_rx_count))
        symbol_lock_acquired   = 1'b0;
        consec_invalid_rx_count = 0;
      end
    end
    else begin
      consec_invalid_rx_count = 0;
    end
  endtask : receive_ts

  // same encode-then-serialize path as drive_ts, just for a repeated Idle symbol
  task automatic drive_idle();
    bit [9:0] encoded [0:PCIE_MAX_LANES-1];

    for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
      encoded[l] = encode_8b10b_symbol(IDLE_SYMBOL, 1'b0, lane_disparity[l]); //D0.0 - D-code
      lane_disparity[l] = next_running_disparity(encoded[l], lane_disparity[l]);
    end

    for (int b = 0; b < 10; b++) begin
      logic [PCIE_MAX_LANES-1:0] tx_p_bits, tx_n_bits;
      @(epCb);
      tx_p_bits = '0;
      tx_n_bits = '0;
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
        if (encoded[l][b]) begin
          tx_p_bits[l] = 1'b1;
          tx_n_bits[l] = 1'b0;
        end
        else begin
          tx_p_bits[l] = 1'b0;
          tx_n_bits[l] = 1'b1;
        end
      end
      epCb.TX_P <= tx_p_bits;
      epCb.TX_N <= tx_n_bits;
    end
  endtask : drive_idle

// Task: run_detect_quiet - no Ordered Sets here, so this relies on
  // ELECTRICAL_IDLE_EXIT_ASSUMED rather than real RX decode (Electrical Idle
  // detection is an analog concept, out of scope for this VIP)
  //-------------------------------------------------------
  task run_detect_quiet(output detect_substate_e next_substate);

    `uvm_info(name, "Entering Detect.Quiet", UVM_MEDIUM)

    // Keep transmitter in Electrical Idle
    epCb.TX_P <= '0;
    epCb.TX_N <= '0;

    repeat (ep_agent_cfg_h.detect_timeout_cycles) begin

      @(epCb);

      if (check_electrical_idle_exit_any_lane()) begin
        `uvm_info(name, "Electrical Idle Exit detected - moving to Detect.Active", UVM_HIGH)
        next_substate = DETECT_ACTIVE;
        return;
      end

    end

    `uvm_info(name, "Detect.Quiet timeout expired - moving to Detect.Active",UVM_HIGH)

    next_substate = DETECT_ACTIVE;

  endtask : run_detect_quiet

  // Task: run_detect_active
  //-------------------------------------------------------
  task run_detect_active(output ltssm_state_e next_state);

    bit [PCIE_MAX_LANES-1:0] pass1_mask;
    bit [PCIE_MAX_LANES-1:0] pass2_mask;
    bit [PCIE_MAX_LANES-1:0] expected_mask;

    `uvm_info(name, "Entering Detect.Active", UVM_MEDIUM)

    expected_mask = '0;
    for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++)
      expected_mask[lane] = 1'b1;

    // First Receiver Detection
    pass1_mask = perform_receiver_detection_all_lanes();

    if (pass1_mask == '0) begin
      `uvm_info(name, "No receiver detected - returning to Detect.Quiet",UVM_HIGH)
      next_state = DETECT_ST;
      return;
    end

    if (pass1_mask == expected_mask) begin
      `uvm_info(name, "Receiver detected on all active lanes - moving to Polling",UVM_HIGH)
      next_state = POLLING_ST;
      return;
    end

    `uvm_info(name, "Partial receiver detection - retrying Receiver Detection", UVM_HIGH)

    repeat (ep_agent_cfg_h.detect_timeout_cycles)
      @(epCb);

    // Second Receiver Detection
    pass2_mask = perform_receiver_detection_all_lanes();

    if (pass2_mask == expected_mask) begin
      `uvm_info(name, "Receiver detected on retry - moving to Polling", UVM_HIGH)
      next_state = POLLING_ST;
    end
    else begin
      `uvm_info(name, "Receiver detection failed - returning to Detect.Quiet", UVM_HIGH)
      next_state = DETECT_ST;
    end

  endtask : run_detect_active

  // check_electrical_idle_exit_any_lane
  // electrical part so taking assumptions 
  //-------------------------------------------------------
  function automatic bit check_electrical_idle_exit_any_lane();
    return ELECTRICAL_IDLE_EXIT_ASSUMED;
  endfunction : check_electrical_idle_exit_any_lane

  // Function: perform_receiver_detection_all_lanes
  //-------------------------------------------------------
  function automatic bit [PCIE_MAX_LANES-1:0] perform_receiver_detection_all_lanes();

    bit [PCIE_MAX_LANES-1:0] lane_mask;

    lane_mask = '0;

    if(!RX_DETECT_ASSUMED) return lane_mask;

    for(int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++)begin
      lane_mask[lane] = 1'b1;
    end

    `uvm_info(name, $sformatf("Receiver detected on %0d active lane(s). Mask = %0h",ep_agent_cfg_h.active_lanes, lane_mask), UVM_HIGH)

    return lane_mask;

  endfunction : perform_receiver_detection_all_lanes

  // Task: run_linkwidth_start - TX and RX run concurrently (fork/join_none)
  // Phase A: TX sends Link=PAD, RX watches for RC's proposed Link Number
  // Phase B: once latched, TX echoes it back; exits once RC reflects it back
  //          2 consecutive times
  
  task automatic run_linkwidth_start(output config_substate_e next_config_substate,
                                      output ltssm_state_e     next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0] rx_lane_number [0:PCIE_MAX_LANES-1];
    bit rx_valid;
    int unsigned consec_link_match_cnt;
    int unsigned ts_attempt_cnt;
    bit link_latched;

    `uvm_info(name, "Entering Configuration.Linkwidth.Start", UVM_MEDIUM)

    consec_link_match_cnt  = 0;
    ts_attempt_cnt          = 0;
    link_latched            = 1'b0;
    configured_link_number  = PAD_SYMBOL;

    //Same fix as RC and as Polling.Configuration - force a fresh comma-search rather than
    //trusting a phase that may have broken at the prior task's mid-symbol disable fork.
    symbol_lock_acquired = 1'b0;

    fork
      forever drive_ts(OS_TS1, link_latched ? configured_link_number : PAD_SYMBOL,
                        PAD_SYMBOL, 1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc, ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback, ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b0);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;

      if (ts_attempt_cnt == 1 || (ts_attempt_cnt % 32) == 0) begin
        `uvm_info(name, $sformatf("RX (Linkwidth.Start) #%0d: valid=%0d link=0x%0h lane=0x%0h id=0x%0h link_latched=%0d",
                                   ts_attempt_cnt, rx_valid, rx_bytes.sym1_link_number,
                                   rx_lane_number[0], rx_bytes.sym6_15_identifier[0], link_latched), UVM_LOW)
      end

      if (!link_latched) begin
        if (rx_valid && rx_bytes.sym1_link_number != PAD_SYMBOL) begin
          configured_link_number = rx_bytes.sym1_link_number;
          link_latched            = 1'b1;
          consec_link_match_cnt   = 0;
          `uvm_info(name, $sformatf("RC Link Number 0x%0h observed - EP begins echoing",
                                     configured_link_number), UVM_HIGH)
        end
      end
      else begin
        if (rx_valid && rx_bytes.sym1_link_number == configured_link_number &&
            rx_lane_number[0] == PAD_SYMBOL) begin
          consec_link_match_cnt++;
        end
        else begin
          consec_link_match_cnt = 0;
        end

        if (consec_link_match_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, "Configuration.Linkwidth.Start local condition met - waiting for RC", UVM_HIGH)
          ep_ready_linkwidth_start = 1'b1;
          wait_for_partner_ready(rc_ready_linkwidth_start, time'(TIMEOUT_LINKWIDTH_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Linkwidth.Start: RC never reached readiness - returning to Detect")
            disable fork;
            next_state = DETECT_ST;
            return;
          end

          `uvm_info(name, "Configuration.Linkwidth.Start complete - advancing to Linkwidth.Accept", UVM_HIGH)
          disable fork; //stop the TX forever loop before leaving this substate
          next_config_substate = CFG_LINKWIDTH_ACCEPT;
          next_state            = CONFIG_ST;
          return;
        end
      end

      if (ts_attempt_cnt >= ep_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_info(name, "Configuration.Linkwidth.Start timeout - returning to Detect", UVM_HIGH)
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_linkwidth_start

  // Task: run_linkwidth_accept - TX echoes configured_lane_number[] live,
  // updated by the RX loop as new Lane Numbers arrive (handles lane reversal)
  task automatic run_linkwidth_accept(output config_substate_e next_config_substate,
                                       output ltssm_state_e     next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0] rx_lane_number [0:PCIE_MAX_LANES-1];
    bit rx_valid;
    int unsigned ts_attempt_cnt;
    bit use_reversal;

    `uvm_info(name, "Entering Configuration.Linkwidth.Accept", UVM_MEDIUM)

    ts_attempt_cnt = 0;
    use_reversal   = 1'b0;

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL, 1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc, ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback, ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      bit valid_group;

      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;

      if (rx_valid) begin
        use_reversal = detect_lane_reversal(rx_lane_number);

        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          configured_lane_number[l] = use_reversal
                                       ? rx_lane_number[ep_agent_cfg_h.active_lanes-1-l]
                                       : rx_lane_number[l];

        valid_group = 1'b1;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] == PAD_SYMBOL) valid_group = 1'b0;

        if (valid_group) begin
          bit barrier_ok;
          `uvm_info(name, "Configuration.Linkwidth.Accept local condition met - waiting for RC", UVM_HIGH)
          ep_ready_linkwidth_accept = 1'b1;
          wait_for_partner_ready(rc_ready_linkwidth_accept, time'(TIMEOUT_LINKWIDTH_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Linkwidth.Accept: RC never reached readiness - returning to Detect")
            disable fork;
            next_state = DETECT_ST;
            return;
          end

          `uvm_info(name, $sformatf("Valid Lane group received (reversal=%0b) - advancing to Lanenum.Wait",
                                     use_reversal), UVM_HIGH)
          disable fork;
          next_config_substate = CFG_LANENUM_WAIT;
          next_state            = CONFIG_ST;
          return;
        end
      end

      if (ts_attempt_cnt >= ep_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_info(name, "Configuration.Linkwidth.Accept timeout - returning to Detect", UVM_HIGH)
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_linkwidth_accept

  // Function: detect_lane_reversal
  // Returns 1 if the observed Lane Numbers run in descending order across the
  function automatic bit detect_lane_reversal(input bit [7:0] rc_lane [0:PCIE_MAX_LANES-1]);
    for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
      if (rc_lane[l] !== (ep_agent_cfg_h.active_lanes - 1 - l))
        return 1'b0;
    return 1'b1;
  endfunction : detect_lane_reversal

  // Task: run_polling_active (spec 4.2.7.2.1) - same logic as RC's side, just
  // using EP's output-argument convention instead of persistent variables
  //-------------------------------------------------------
  task automatic run_polling_active(output polling_substate_e next_polling_substate,
                                     output ltssm_state_e      next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_rx_match_cnt;
    int unsigned            rx_count_i;
    time                    start_time;

    `uvm_info(name, "Entering Polling.Active", UVM_MEDIUM)

    ts1_tx_count        = 0;
    consec_rx_match_cnt = 0;
    rx_count_i          = 0;
    start_time          = $time;

    fork
      forever begin
        drive_ts(OS_TS1, PAD_SYMBOL, PAD_SYMBOL, 1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc, ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback, ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b0);
        ts1_tx_count++;
      end
    join_none

    forever begin
      rx_count_i++;

      receive_ts(rx_bytes, rx_lane_number, rx_valid);

      //Throttled: full detail every reception would be ~1024 lines just for this one state -
      //print at UVM_LOW only on the first reception and every 128th after; raise verbosity
      //to UVM_HIGH to see every single one.
      if (rx_count_i == 1 || (rx_count_i % 128) == 0) begin
        `uvm_info(name, $sformatf("RX TS1 #%0d: valid=%0d link=0x%0h lane=0x%0h n_fts=0x%0h data_rate=0x%0h train_ctrl=0x%0h id=0x%0h",
                                   rx_count_i, rx_valid, rx_bytes.sym1_link_number, rx_lane_number[0],
                                   rx_bytes.sym3_n_fts, rx_bytes.sym4_data_rate_id,
                                   rx_bytes.sym5_training_ctrl, rx_bytes.sym6_15_identifier[0]),
                  UVM_LOW)
      end
      else begin
        `uvm_info(name, $sformatf("RX TS1 #%0d: valid=%0d link=0x%0h lane=0x%0h n_fts=0x%0h data_rate=0x%0h train_ctrl=0x%0h id=0x%0h",
                                   rx_count_i, rx_valid, rx_bytes.sym1_link_number, rx_lane_number[0],
                                   rx_bytes.sym3_n_fts, rx_bytes.sym4_data_rate_id,
                                   rx_bytes.sym5_training_ctrl, rx_bytes.sym6_15_identifier[0]),
                  UVM_HIGH)
      end

      if (rx_valid && rx_bytes.sym6_15_identifier[0] == TS1_ID_BYTE &&
          rx_bytes.sym1_link_number == PAD_SYMBOL &&
          rx_lane_number[0] == PAD_SYMBOL) begin
        consec_rx_match_cnt++;
      end
      else begin
        consec_rx_match_cnt = 0;
      end

      if (ts1_tx_count >= TS1_1024_COUNT && consec_rx_match_cnt >= CONSEC_TS_COUNT) begin
        `uvm_info(name, "Polling.Active complete - advancing to Polling.Configuration", UVM_HIGH)
        disable fork;
        next_polling_substate = POLLING_CONFIG;
        next_state             = POLLING_ST;
        return;
      end

      if (($time - start_time) >= (POLLING_TIMEOUT_MS * 1ms)) begin
        `uvm_info(name, "Polling.Active timeout - returning to Detect", UVM_HIGH)
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_polling_active

  // Task: run_polling_configuration (spec 4.2.7.2.3) - same conventions as
  // run_polling_active above
  //-------------------------------------------------------
  task automatic run_polling_configuration(output polling_substate_e next_polling_substate,
                                            output ltssm_state_e      next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    bit                     first_ts2_received;
    int unsigned            consec_rx_match_cnt;
    int unsigned            rx_attempt_i;
    time                    start_time;

    `uvm_info(name, "Entering Polling.Configuration", UVM_MEDIUM)

    ts2_tx_count_complete = 0;
    first_ts2_received     = 1'b0;
    consec_rx_match_cnt    = 0;
    rx_attempt_i            = 0;
    start_time              = $time;

    // same fix as RC - the previous state's TX thread could get killed mid-symbol,
    // breaking alignment; forcing a fresh comma-search here self-corrects it
    symbol_lock_acquired = 1'b0;

    fork
      forever begin
        drive_ts(OS_TS2, PAD_SYMBOL, PAD_SYMBOL, 1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc, ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback, ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b0);
        if (first_ts2_received) ts2_tx_count_complete++;
      end
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      rx_attempt_i++;

      if (rx_attempt_i == 1 || (rx_attempt_i % 128) == 0) begin
        `uvm_info(name, $sformatf("RX TS2 #%0d: valid=%0d link=0x%0h lane=0x%0h id=0x%0h ts2_tx_count_complete=%0d",
                                   rx_attempt_i, rx_valid, rx_bytes.sym1_link_number,
                                   rx_lane_number[0], rx_bytes.sym6_15_identifier[0],
                                   ts2_tx_count_complete), UVM_LOW)
      end

      if (rx_valid && rx_bytes.sym6_15_identifier[0] == TS2_ID_BYTE &&
          rx_bytes.sym1_link_number == PAD_SYMBOL &&
          rx_lane_number[0] == PAD_SYMBOL) begin
        if (!first_ts2_received) first_ts2_received = 1'b1;
        consec_rx_match_cnt++;
      end
      else begin
        consec_rx_match_cnt = 0;
      end

      if (ts2_tx_count_complete >= MIN_TS2_TX_COMPLETE &&
          consec_rx_match_cnt   >= CONSEC_TS2_COMPLETE) begin
        bit barrier_ok;
        `uvm_info(name, "Polling.Configuration local condition met - waiting for RC", UVM_HIGH)
        ep_ready_polling_config = 1'b1;
        wait_for_partner_ready(rc_ready_polling_config, time'(2 * POLLING_TIMEOUT_MS * 1ms), barrier_ok);
        //NOT cleared here anymore - see race condition note where these flags are declared.

        if (!barrier_ok) begin
          `uvm_error(name, "Polling.Configuration: RC never reached readiness - returning to Detect")
          disable fork;
          next_state = DETECT_ST;
          return;
        end

        `uvm_info(name, "Polling.Configuration complete - advancing to Configuration", UVM_HIGH)
        disable fork;
        next_state = CONFIG_ST;
        return;
      end

      if (($time - start_time) >= (2 * POLLING_TIMEOUT_MS * 1ms)) begin
        `uvm_info(name, "Polling.Configuration timeout - returning to Detect", UVM_HIGH)
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_polling_configuration

  //-------------------------------------------------------
  // Task: receive_idle    [NEW - mirrors RC's, needed by run_configuration_idle below]
  //-------------------------------------------------------
  task automatic receive_idle(output bit [7:0] rx_byte [0:PCIE_MAX_LANES-1],
                               output bit       rx_ok   [0:PCIE_MAX_LANES-1]);
    bit [9:0] rx_encoded [0:PCIE_MAX_LANES-1];
    bit       all_ok;

    // if the watchdog forced a re-lock, search for IDLE_SYMBOL's own pattern -
    // a COM search can never succeed here since no COM is sent during this phase
    if (!symbol_lock_acquired) begin
      bit [9:0] locked_code [0:PCIE_MAX_LANES-1];
      bit       lock_found;
      acquire_idle_symbol_lock(locked_code, lock_found);
      if (!lock_found) begin
        foreach (rx_ok[l]) rx_ok[l] = 1'b0;
        foreach (rx_byte[l]) rx_byte[l] = '0;
        return;
      end
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
        bit decoded_is_k;
        decode_8b10b_symbol(locked_code[l], rx_lane_disparity[l], rx_byte[l], decoded_is_k, rx_ok[l]);
        rx_lane_disparity[l] = next_running_disparity(locked_code[l], rx_lane_disparity[l]);
        if (!rx_ok[l] || decoded_is_k) rx_ok[l] = 1'b0;
      end
      consec_invalid_rx_count = 0;
      return;
    end

    for (int b = 0; b < 10; b++) begin
      @(epCb);
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
        rx_encoded[l][b] = epCb.RX_P[l];
    end

    all_ok = 1'b1;
    for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
      bit decoded_is_k;
      decode_8b10b_symbol(rx_encoded[l], rx_lane_disparity[l], rx_byte[l], decoded_is_k, rx_ok[l]);
      rx_lane_disparity[l] = next_running_disparity(rx_encoded[l], rx_lane_disparity[l]);
      // must be a legal decode AND actually be Idle - a legal-but-wrong byte
      // would otherwise pass forever with no warning ever firing
      if (!rx_ok[l] || decoded_is_k || rx_byte[l] != IDLE_SYMBOL) all_ok = 1'b0;
    end

    // same re-lock watchdog as receive_ts()
    if (!all_ok) begin
      consec_invalid_rx_count++;
      if (consec_invalid_rx_count >= MAX_CONSEC_INVALID_RX) begin
        `uvm_warning(name, $sformatf("%0d consecutive invalid Idle receptions - forcing symbol re-lock",
                                      consec_invalid_rx_count))
        symbol_lock_acquired    = 1'b0;
        consec_invalid_rx_count = 0;
      end
    end
    else begin
      consec_invalid_rx_count = 0;
    end
  endtask : receive_idle

  //---------------------------------------------------------------------------------------------------------------------------------
  //    POLLING COMPLIANCE   [NEW - mirrors RC's]
  //---------------------------------------------------------------------------------------------------------------------------------
  task automatic run_polling_compliance(output polling_substate_e next_polling_substate,
                                         output ltssm_state_e      next_state);
    `uvm_info(name, "Entering Polling.Compliance", UVM_MEDIUM)

    forever begin
      drive_ts(OS_TS1, PAD_SYMBOL, PAD_SYMBOL,
                1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b0);

      if (exit_compliance_req) begin
        `uvm_info(name, "Polling.Compliance: exit requested", UVM_LOW)
        exit_compliance_req = 1'b0;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_polling_compliance

  //---------------------------------------------------------------------------------------------------------------------------------
  //    CONFIGURATION.LANENUM    [NEW - mirrors RC's]
  //---------------------------------------------------------------------------------------------------------------------------------
  task automatic run_configuration_lanenum_wait(output config_substate_e next_config_substate,
                                                  output ltssm_state_e     next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_match_cnt;
    int unsigned            ts_attempt_cnt;
    bit                     valid_lane_group;

    `uvm_info(name, "Entering Configuration.Lanenum.Wait", UVM_MEDIUM)

    consec_match_cnt = 0;
    ts_attempt_cnt   = 0;

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                        1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                        ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                        ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;

      if (rx_valid) begin
        valid_lane_group = 1'b1;
        if (rx_bytes.sym1_link_number != configured_link_number) valid_lane_group = 1'b0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) valid_lane_group = 1'b0;

        consec_match_cnt = valid_lane_group ? consec_match_cnt + 1 : 0;

        if (consec_match_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, "Configuration.Lanenum.Wait local condition met - waiting for RC", UVM_HIGH)
          ep_ready_lanenum_wait = 1'b1;
          wait_for_partner_ready(rc_ready_lanenum_wait, time'(TIMEOUT_LANENUM_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Lanenum.Wait: RC never reached readiness - returning to Detect")
            disable fork;
            next_state = DETECT_ST;
            return;
          end

          `uvm_info(name, "Configuration.Lanenum.Wait completed", UVM_HIGH)
          disable fork;
          next_config_substate = CFG_LANENUM_ACCEPT;
          next_state             = CONFIG_ST;
          return;
        end
      end

      if (ts_attempt_cnt >= ep_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Configuration.Lanenum.Wait Timeout")
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_configuration_lanenum_wait

  task automatic run_configuration_lanenum_accept(output config_substate_e next_config_substate,
                                                    output ltssm_state_e     next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_match_cnt;
    int unsigned            ts_attempt_cnt;
    bit                     valid_group;
    bit                     smaller_link_detected;
    bit                     any_non_pad;

    `uvm_info(name, "Entering Configuration.Lanenum.Accept", UVM_MEDIUM)

    consec_match_cnt      = 0;
    ts_attempt_cnt         = 0;
    smaller_link_detected = 1'b0;

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                        1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                        ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                        ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;

      if (rx_valid) begin
        valid_group = 1'b1;
        if (rx_bytes.sym1_link_number != configured_link_number) valid_group = 1'b0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) valid_group = 1'b0;

        smaller_link_detected = 1'b0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if ((configured_lane_number[l] != PAD_SYMBOL) && (rx_lane_number[l] == PAD_SYMBOL))
            smaller_link_detected = 1'b1;

        consec_match_cnt = valid_group ? consec_match_cnt + 1 : 0;

        if (consec_match_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, "Configuration.Lanenum.Accept local condition met - waiting for RC", UVM_HIGH)
          ep_ready_lanenum_accept = 1'b1;
          wait_for_partner_ready(rc_ready_lanenum_accept, time'(TIMEOUT_LANENUM_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Lanenum.Accept: RC never reached readiness - returning to Detect")
            disable fork;
            next_state = DETECT_ST;
            return;
          end

          `uvm_info(name, "Lane Number negotiation accepted", UVM_HIGH)
          disable fork;
          next_config_substate = CFG_COMPLETE;
          next_state             = CONFIG_ST;
          return;
        end

        if (smaller_link_detected) begin
          `uvm_info(name, "Reducing negotiated Link Width", UVM_HIGH)
          for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
            configured_lane_number[l] = rx_lane_number[l];
          disable fork;
          next_config_substate = CFG_LANENUM_WAIT;
          next_state             = CONFIG_ST;
          return;
        end

        any_non_pad = 1'b0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != PAD_SYMBOL) any_non_pad = 1'b1;

        if (!any_non_pad) begin
          `uvm_warning(name, "All received Lane Numbers are PAD")
          disable fork;
          next_state = DETECT_ST;
          return;
        end
      end

      if (ts_attempt_cnt >= ep_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Configuration.Lanenum.Accept Timeout")
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_configuration_lanenum_accept

  //---------------------------------------------------------------------------------------------------------------------------------
  //    CONFIGURATION.COMPLETE / IDLE    [NEW - mirrors RC's]
  //---------------------------------------------------------------------------------------------------------------------------------
  task automatic run_configuration_complete(output config_substate_e next_config_substate,
                                              output ltssm_state_e     next_state);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_ts2_cnt;
    int unsigned            ts_attempt_cnt;
    bit                     valid_group;

    `uvm_info(name, "Entering Configuration.Complete", UVM_MEDIUM)

    consec_ts2_cnt = 0;
    ts_attempt_cnt = 0;

    fork
      forever drive_ts(OS_TS2, configured_link_number, PAD_SYMBOL,
                        1'b0, ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                        ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                        ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;

      if (rx_valid) begin
        valid_group = 1'b1;
        if (rx_bytes.sym1_link_number != configured_link_number) valid_group = 1'b0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) valid_group = 1'b0;
        if (rx_bytes.sym6_15_identifier[0] != TS2_ID_BYTE) valid_group = 1'b0;

        consec_ts2_cnt = valid_group ? consec_ts2_cnt + 1 : 0;

        if (consec_ts2_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, "Configuration.Complete local condition met - waiting for RC", UVM_HIGH)
          ep_ready_complete = 1'b1;
          wait_for_partner_ready(rc_ready_complete, time'(TIMEOUT_COMPLETE_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Complete: RC never reached readiness - returning to Detect")
            disable fork;
            next_state = DETECT_ST;
            return;
          end

          `uvm_info(name, "Configuration.Complete Finished", UVM_HIGH)
          disable fork;
          next_config_substate = CFG_IDLE;
          next_state             = CONFIG_ST;
          return;
        end
      end

      if (ts_attempt_cnt >= ep_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Configuration.Complete Timeout")
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_configuration_complete

  task automatic run_configuration_idle(output ltssm_state_e next_state);
    bit [7:0]    rx_byte [0:PCIE_MAX_LANES-1];
    bit          rx_ok   [0:PCIE_MAX_LANES-1];
    bit          all_lanes_idle;
    int unsigned idle_attempt_cnt;
    int unsigned local_idle_tx_count;
    int unsigned local_idle_rx_count;
    time         start_time;

    `uvm_info(name, "Entering Configuration.Idle", UVM_MEDIUM)

    local_idle_rx_count = 0;
    local_idle_tx_count = 0;
    idle_attempt_cnt     = 0;
    start_time           = $time;

    fork
      forever begin
        drive_idle();
        local_idle_tx_count++;
      end
    join_none

    forever begin
      receive_idle(rx_byte, rx_ok);
      idle_attempt_cnt++;

      all_lanes_idle = 1'b1;
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
        if (!(rx_ok[l] && (rx_byte[l] == IDLE_SYMBOL))) all_lanes_idle = 1'b0;

      local_idle_rx_count = all_lanes_idle ? local_idle_rx_count + 1 : 0;

      if ((local_idle_rx_count >= MIN_IDLE_RX) && (local_idle_tx_count >= MIN_IDLE_TX)) begin
        bit barrier_ok;
        `uvm_info(name, $sformatf("Configuration.Idle: %0d consecutive REAL Idle symbols confirmed (tx=%0d)",
                                   local_idle_rx_count, local_idle_tx_count), UVM_LOW)
        `uvm_info(name, "Configuration.Idle local condition met - waiting for RC", UVM_HIGH)
        ep_ready_idle = 1'b1;
        wait_for_partner_ready(rc_ready_idle, time'(TIMEOUT_IDLE_MS * 1ms), barrier_ok);
        //NOT cleared here anymore - see race condition note where these flags are declared.

        if (!barrier_ok) begin
          `uvm_error(name, "Configuration.Idle: RC never reached readiness - returning to Detect")
          disable fork;
          next_state = DETECT_ST;
          return;
        end

        `uvm_info(name, "Configuration.Idle completed - Link Up (L0)", UVM_LOW)
        disable fork;
        next_state = L0_ST;
        return;
      end

      if (($time - start_time) >= (TIMEOUT_IDLE_MS * 1ms)) begin
        `uvm_error(name, "Configuration.Idle Timeout")
        disable fork;
        next_state = DETECT_ST;
        return;
      end
    end
  endtask : run_configuration_idle

  // lightweight RX helper for run_l0()'s error/idle tracking - lane 0 only
  task automatic sample_one_symbol(output bit [7:0] byte_val, output bit is_k, output bit valid);
    bit [9:0] code;
    for (int b = 0; b < 10; b++) begin
      @(epCb);
      code[b] = epCb.RX_P[0];
    end
    decode_8b10b_symbol(code, rx_lane_disparity[0], byte_val, is_k, valid);
    rx_lane_disparity[0] = next_running_disparity(code, rx_lane_disparity[0]);
  endtask : sample_one_symbol

  // ---- drive_symbol_stream / drive_skp (from RC BFM) ----
  task automatic drive_symbol_stream(input bit [7:0] byte_stream [], input bit is_k_stream []);
    for (int s = 0; s < byte_stream.size(); s++) begin
      bit [9:0] encoded [0:PCIE_MAX_LANES-1];

      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
        encoded[l] = encode_8b10b_symbol(byte_stream[s], is_k_stream[s], lane_disparity[l]);
        lane_disparity[l] = next_running_disparity(encoded[l], lane_disparity[l]);
      end

      for (int b = 0; b < 10; b++) begin
        logic [PCIE_MAX_LANES-1:0] tx_p_bits, tx_n_bits;
        @(epCb);
        tx_p_bits = '0;
        tx_n_bits = '0;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++) begin
          if (encoded[l][b]) begin
            tx_p_bits[l] = 1'b1;
            tx_n_bits[l] = 1'b0;
          end
          else begin
            tx_p_bits[l] = 1'b0;
            tx_n_bits[l] = 1'b1;
          end
        end
        epCb.TX_P <= tx_p_bits;
        epCb.TX_N <= tx_n_bits;
      end
    end
  endtask : drive_symbol_stream

  task automatic drive_skp();
    bit [7:0] stream [];
    bit       is_k   [];
    stream = new[4];
    is_k   = new[4];
    stream[0] = COM_SYMBOL; is_k[0] = 1'b1;
    stream[1] = SKP_SYMBOL; is_k[1] = 1'b1;
    stream[2] = SKP_SYMBOL; is_k[2] = 1'b1;
    stream[3] = SKP_SYMBOL; is_k[3] = 1'b1;
    drive_symbol_stream(stream, is_k);
  endtask : drive_skp

  // -----------------------------------------------------------------------
  // 128b/130b lane-level primitives (Gen3-Gen5).
  // Header is transmitted H0 then H1; payload is transmitted byte-wise S0..S7.
  // This BFM currently applies identical ordered-set payloads to active lanes.
  // -----------------------------------------------------------------------
  task automatic drive_128b130b_block(input bit [127:0] payload,
                                       input bit ordered_set_block);
    bit tx_bit;
    for (int bit_idx = 0; bit_idx < 130; bit_idx++) begin
      if (bit_idx == 0) tx_bit = ordered_set_block;       // H0
      else if (bit_idx == 1) tx_bit = !ordered_set_block; // H1
      else tx_bit = payload[bit_idx-2];
      @(epCb);
      begin
        logic [PCIE_MAX_LANES-1:0] p_bits, n_bits;
        p_bits = '0;
        n_bits = '0;
        for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
          p_bits[lane] = tx_bit;
          n_bits[lane] = ~tx_bit;
        end
        epCb.TX_P <= p_bits;
        epCb.TX_N <= n_bits;
      end
    end
  endtask : drive_128b130b_block

  // Receive one aligned block from every active lane. This functional model
  // assumes zero lane skew; it does not implement an elastic deskew buffer.
  task automatic receive_128b130b_block(output bit [127:0] payload [0:PCIE_MAX_LANES-1],
                                          output bit ordered_set_block,
                                          output bit valid);
    bit [PCIE_MAX_LANES-1:0] h0, h1;
    for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) payload[lane] = '0;
    valid = 1'b1;
    @epCb; h0 = epCb.RX_P;
    @epCb; h1 = epCb.RX_P;
    if ((h0[0] === 1'b1) && (h1[0] === 1'b0)) ordered_set_block = 1'b1;
    else if ((h0[0] === 1'b0) && (h1[0] === 1'b1)) ordered_set_block = 1'b0;
    else begin ordered_set_block = 1'b0; valid = 1'b0; end
    for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
      if (!((h0[lane] === 1'b1 && h1[lane] === 1'b0) ||
            (h0[lane] === 1'b0 && h1[lane] === 1'b1))) valid = 1'b0;
      if ((h0[lane] !== h0[0]) || (h1[lane] !== h1[0])) valid = 1'b0;
    end
    for (int bit_idx = 0; bit_idx < 128; bit_idx++) begin
      logic [PCIE_MAX_LANES-1:0] sampled;
      @epCb; sampled = epCb.RX_P;
      for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++)
        payload[lane][bit_idx] = sampled[lane];
    end
  endtask : receive_128b130b_block

  // Build the rate-specific EIEOS payload used for block alignment:
  // Gen3: alternating 00/FF Symbols; Gen4: pairs; Gen5: groups of four.
  task automatic build_128b130b_eieos_payload(output bit [127:0] payload);
    int unsigned group_size;
    payload = '0;
    case (current_speed)
      GEN3: group_size = 1;
      GEN4: group_size = 2;
      GEN5: group_size = 4;
      default: group_size = 1;
    endcase
    for (int sym = 0; sym < 16; sym++) begin
      payload[(sym*8) +: 8] = (((sym / group_size) % 2) == 0) ? 8'h00 : 8'hFF;
    end
  endtask : build_128b130b_eieos_payload

  task automatic drive_128b130b_eieosq();
    bit [127:0] eieos_payload;
    int unsigned eieos_count;
    build_128b130b_eieos_payload(eieos_payload);
    // EIEOSQ is two consecutive EIEOS at 32 GT/s; one at 8/16 GT/s.
    eieos_count = (current_speed == GEN5) ? 2 : 1;
    repeat (eieos_count) drive_128b130b_block(eieos_payload, 1'b1);
  endtask : drive_128b130b_eieosq

  // Sliding bit-window search for EIEOS. This model assumes zero lane skew;
  // per-lane windows are checked, but no elastic deskew buffer is modeled.
  task automatic wait_for_128b130b_eieos_alignment(output bit all_lanes_aligned);
    bit [129:0] expected;
    bit [129:0] window [0:PCIE_MAX_LANES-1];
    bit [127:0] eieos_payload;
    time start_time;
    build_128b130b_eieos_payload(eieos_payload);
    expected = '0;
    expected[129] = 1'b1;
    expected[128] = 1'b0;
    for (int i=0; i<128; i++) expected[127-i]=eieos_payload[i];
    for (int lane=0; lane<PCIE_MAX_LANES; lane++) window[lane]='0;
    all_lanes_aligned=1'b0;
    start_time=$time;
    // Require every lane to see the same EIEOS boundary on the same cycle.
    // Lane skew is an explicit project assumption; no deskew buffer is modeled.
    while (!all_lanes_aligned && (($time-start_time)<(RECOVERY_TIMEOUT_MS*1ms))) begin
      bit all_match;
      @epCb;
      all_match=1'b1;
      for (int lane=0; lane<ep_agent_cfg_h.active_lanes; lane++) begin
        window[lane]={window[lane][128:0], epCb.RX_P[lane]};
        if (window[lane]!=expected) all_match=1'b0;
      end
      all_lanes_aligned=all_match;
    end
    if (!all_lanes_aligned) begin
      `uvm_error(name,"128b/130b EIEOS alignment timeout or lane skew on active lanes")
      return;
    end
    if (current_speed==GEN5) begin
      for (int lane=0; lane<ep_agent_cfg_h.active_lanes; lane++) window[lane]='0;
      repeat (130) begin
        @epCb;
        for (int lane=0; lane<ep_agent_cfg_h.active_lanes; lane++)
          window[lane]={window[lane][128:0], epCb.RX_P[lane]};
      end
      for (int lane=0; lane<ep_agent_cfg_h.active_lanes; lane++) begin
        if (window[lane]!=expected) begin
          `uvm_error(name,$sformatf("Gen5 EIEOSQ second block mismatch on lane %0d",lane))
          all_lanes_aligned=1'b0;
        end
      end
    end
  endtask : wait_for_128b130b_eieos_alignment

  // -----------------------------------------------------------------------
  // Gen3-Gen5 TS1/TS2 transport: 128b/130b Ordered-Set Block.
  // The legacy replica/parity framing and 8b/10b encoder are intentionally
  // removed. Symbols follow PCIe Base Spec 6.0 Tables 4-25 and 4-26.
  // -----------------------------------------------------------------------
  // PCIe Gen3-Gen5 128b/130b scrambler (PCIe Base Spec 6.0, 4.2.2.4
  // and Appendix C.2). The same byte transform performs scrambling and
  // descrambling; the LFSR advances once per Symbol, including bypassed
  // Symbol 0. EIEOS itself bypasses the LFSR and reloads the lane seed.
  function automatic bit [22:0] next_128b130b_lfsr(input bit [22:0] lfsr);
    bit [22:0] n;
    n[22] = lfsr[14]^lfsr[16]^lfsr[18]^lfsr[20]^lfsr[21]^lfsr[22];
    n[21] = lfsr[13]^lfsr[15]^lfsr[17]^lfsr[19]^lfsr[20]^lfsr[21];
    n[20] = lfsr[12]^lfsr[19]^lfsr[21];
    n[19] = lfsr[11]^lfsr[18]^lfsr[20]^lfsr[22];
    n[18] = lfsr[10]^lfsr[17]^lfsr[19]^lfsr[21];
    n[17] = lfsr[9]^lfsr[16]^lfsr[18]^lfsr[20]^lfsr[22];
    n[16] = lfsr[8]^lfsr[15]^lfsr[17]^lfsr[19]^lfsr[21]^lfsr[22];
    n[15] = lfsr[7]^lfsr[22];
    n[14] = lfsr[6]^lfsr[21];
    n[13] = lfsr[5]^lfsr[20]^lfsr[22];
    n[12] = lfsr[4]^lfsr[19]^lfsr[21]^lfsr[22];
    n[11] = lfsr[3]^lfsr[18]^lfsr[20]^lfsr[21]^lfsr[22];
    n[10] = lfsr[2]^lfsr[17]^lfsr[19]^lfsr[20]^lfsr[21]^lfsr[22];
    n[9]  = lfsr[1]^lfsr[16]^lfsr[18]^lfsr[19]^lfsr[20]^lfsr[21];
    n[8]  = lfsr[0]^lfsr[15]^lfsr[17]^lfsr[18]^lfsr[19]^lfsr[20];
    n[7]  = lfsr[17]^lfsr[19]^lfsr[20]^lfsr[21];
    n[6]  = lfsr[16]^lfsr[18]^lfsr[19]^lfsr[20]^lfsr[22];
    n[5]  = lfsr[15]^lfsr[17]^lfsr[18]^lfsr[19]^lfsr[21]^lfsr[22];
    n[4]  = lfsr[17];
    n[3]  = lfsr[16];
    n[2]  = lfsr[15]^lfsr[22];
    n[1]  = lfsr[16]^lfsr[18]^lfsr[20]^lfsr[22];
    n[0]  = lfsr[15]^lfsr[17]^lfsr[19]^lfsr[21]^lfsr[22];
    return n;
  endfunction

  function automatic bit [7:0] scramble_128b130b_byte(input bit [22:0] lfsr,
                                                       input bit [7:0] data_in);
    bit [7:0] d;
    d[7] = data_in[7]^lfsr[15]^lfsr[17]^lfsr[19]^lfsr[21]^lfsr[22];
    d[6] = data_in[6]^lfsr[16]^lfsr[18]^lfsr[20]^lfsr[22];
    d[5] = data_in[5]^lfsr[17]^lfsr[19]^lfsr[21];
    d[4] = data_in[4]^lfsr[18]^lfsr[20]^lfsr[22];
    d[3] = data_in[3]^lfsr[19]^lfsr[21];
    d[2] = data_in[2]^lfsr[20]^lfsr[22];
    d[1] = data_in[1]^lfsr[21];
    d[0] = data_in[0]^lfsr[22];
    return d;
  endfunction

  function automatic bit [22:0] lane_scrambler_seed(input int unsigned lane_number);
    case (lane_number % 8)
      0: return 23'h1DBFBC;
      1: return 23'h0607BB;
      2: return 23'h1EC760;
      3: return 23'h18C0DB;
      4: return 23'h010F12;
      5: return 23'h19CFC9;
      6: return 23'h0277CE;
      default: return 23'h1BB807;
    endcase
  endfunction

  task automatic initialize_128b130b_scramblers();
    for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
      int unsigned lane_id;
      lane_id = (configured_lane_number[lane] == PAD_SYMBOL) ? lane : configured_lane_number[lane];
      tx_128b130b_lfsr[lane] = lane_scrambler_seed(lane_id);
      rx_128b130b_lfsr[lane] = lane_scrambler_seed(lane_id);
    end
  endtask

  task automatic build_128b130b_ts_payload(input modified_ts_bytes_t content,
                                             input bit [7:0] lane_number,
                                             output bit [127:0] payload);
    bit [7:0] sym [0:15];
    bit parity;

    foreach (sym[i]) sym[i] = 8'h00;
    sym[0] = content.id;                 // 1Eh TS1, 2Dh TS2
    sym[1] = content.link_number;
    sym[2] = (content.lane_number == PAD_SYMBOL) ? lane_number : content.lane_number;
    sym[3] = content.n_fts;
    sym[4] = content.data_rate_id;
    sym[5] = 8'h00;                     // Training Control: deasserted defaults

    // In 128b/130b TS1/TS2, EC occupies Symbol 6[1:0]. The project
    // constants retain their legacy [7:6] representation; translate here.
    if (content.id == MOD_TS1_ID) begin
      sym[6] = {6'b0, content.ec_byte[7:6]};
      sym[7] = content.payload;         // FS (EC=01) or pre-cursor coefficient
    end
    else begin
      // Preserve EC in Symbol 6[1:0]; other request fields use defaults.
      // EQ TS2 Symbol 7: Use Preset/valid bit, 4-bit preset, reserved bits,
      // and a deasserted Transmitter Precode Request.
      sym[6] = {6'b0, content.ec_byte[7:6]};
      sym[7] = {1'b1, content.payload[3:0], 2'b00, 1'b0};
    end
    if (content.id == MOD_TS1_ID) begin
      sym[8] = 8'h00;                   // LF or cursor coefficient (default)
      sym[9] = 8'h00;                   // post-cursor + parity
      parity = (^sym[6]) ^ (^sym[7]) ^ (^sym[8]) ^ (^sym[9][6:0]);
      sym[9][7] = parity;
      for (int i = 10; i <= 15; i++) sym[i] = 8'h4A;
    end
    else begin
      // TS2 has no TS1 coefficient parity byte: Symbols 8-13 are 45h.
      for (int i = 8; i <= 15; i++) sym[i] = 8'h45;
    end
    // Symbol 14/15 may be replaced by DC-balance symbols when required; this
    // BFM currently sends the scrambled identifier value instead.

    payload = '0;
    for (int i = 0; i < 16; i++) payload[(i*8) +: 8] = sym[i];
  endtask : build_128b130b_ts_payload

  task automatic drive_128b130b_ts(input modified_ts_bytes_t content);
    bit [127:0] lane_payload [0:PCIE_MAX_LANES-1];
    bit tx_bit;
    for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
      bit [7:0] sym_byte;
      build_128b130b_ts_payload(content, configured_lane_number[lane], lane_payload[lane]);
      for (int sym_idx = 0; sym_idx < 16; sym_idx++) begin
        sym_byte = lane_payload[lane][(sym_idx*8) +: 8];
        if (sym_idx != 0) sym_byte = scramble_128b130b_byte(tx_128b130b_lfsr[lane], sym_byte);
        lane_payload[lane][(sym_idx*8) +: 8] = sym_byte;
        tx_128b130b_lfsr[lane] = next_128b130b_lfsr(tx_128b130b_lfsr[lane]);
      end
    end

    for (int bit_idx = 0; bit_idx < 130; bit_idx++) begin
      @(epCb);
      begin
        logic [PCIE_MAX_LANES-1:0] p_bits, n_bits;
        p_bits = '0;
        n_bits = '0;
        for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
          if (bit_idx == 0) tx_bit = 1'b1;       // Ordered-Set Header H0
          else if (bit_idx == 1) tx_bit = 1'b0;  // Ordered-Set Header H1
          else tx_bit = lane_payload[lane][bit_idx-2];
          p_bits[lane] = tx_bit;
          n_bits[lane] = ~tx_bit;
        end
        epCb.TX_P <= p_bits;
        epCb.TX_N <= n_bits;
      end
    end
  endtask : drive_128b130b_ts

  // Keep Recovery TS streams on complete 130-bit block boundaries. The RX
  // parser can finish a block before the local TX loop does; killing that
  // loop with disable fork can truncate a block after the TX scrambler has
  // already advanced for it. A requested stop takes effect after the current
  // block has fully reached the pins.
  task automatic drive_128b130b_ts_until_stop(ref modified_ts_bytes_t content,
                                               ref bit stop_requested,
                                               ref bit tx_stopped);
    tx_stopped = 1'b0;
    forever begin
      drive_128b130b_ts(content);
      if (stop_requested) begin
        tx_stopped = 1'b1;
        return;
      end
    end
  endtask : drive_128b130b_ts_until_stop

  task automatic receive_128b130b_ts(output modified_ts_bytes_t content, output bit valid);
    bit [127:0] payload [0:PCIE_MAX_LANES-1];
    bit ordered_set_block;
    bit [7:0] sym [0:PCIE_MAX_LANES-1][0:15];
    bit parity;

    receive_128b130b_block(payload, ordered_set_block, valid);
    for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
      for (int i = 0; i < 16; i++) begin
        sym[lane][i] = payload[lane][(i*8) +: 8];
        if (i != 0) sym[lane][i] = scramble_128b130b_byte(rx_128b130b_lfsr[lane], sym[lane][i]);
        rx_128b130b_lfsr[lane] = next_128b130b_lfsr(rx_128b130b_lfsr[lane]);
      end
      parity = (^sym[lane][6]) ^ (^sym[lane][7]) ^ (^sym[lane][8]) ^ (^sym[lane][9][6:0]);
      if ((sym[lane][0] != MOD_TS1_ID && sym[lane][0] != MOD_TS2_ID) ||
          (sym[lane][2] != configured_lane_number[lane]) ||
          (sym[lane][4][0] != 1'b0)) valid = 1'b0; // Gen3-Gen5 model is non-Flit.
      if (lane != 0 && ((sym[lane][0] != sym[0][0]) ||
                        (sym[lane][1] != sym[0][1]) ||
                        (sym[lane][3] != sym[0][3]) ||
                        (sym[lane][4] != sym[0][4]) ||
                        (sym[lane][5] != sym[0][5]) ||
                        (sym[lane][6] != sym[0][6]) ||
                        (sym[lane][7] != sym[0][7]) ||
                        (sym[lane][8] != sym[0][8]) ||
                        (sym[lane][9] != sym[0][9]))) valid = 1'b0;
      if (sym[lane][0] == MOD_TS1_ID) begin
        if (sym[lane][9][7] != parity) valid = 1'b0;
        for (int i = 10; i <= 13; i++) if (sym[lane][i] != 8'h4A) valid = 1'b0;
        for (int i = 14; i <= 15; i++) if (sym[lane][i] != 8'h4A) valid = 1'b0;
      end
      else if (sym[lane][0] == MOD_TS2_ID) begin
        for (int i = 8; i <= 15; i++) if (sym[lane][i] != 8'h45) valid = 1'b0;
      end
    end

    content.id           = sym[0][0];
    content.link_number  = sym[0][1];
    content.lane_number  = sym[0][2];
    content.n_fts        = sym[0][3];
    content.data_rate_id = sym[0][4];
    content.ec_byte      = {sym[0][6][1:0], 6'b0};
    // Return the decoded preset nibble for EQ TS2; TS1 returns its fixed
    // project-level echo field unchanged.
    content.payload      = (sym[0][0] == MOD_TS2_ID) ? {4'b0, sym[0][7][6:3]} : sym[0][7];
    if (!ordered_set_block) valid = 1'b0;
  endtask : receive_128b130b_ts

  //-------------------------------------------------------
  // Task: run_l0 - mirrors RC's run_l0(), with EP's output-argument convention.
  // Transmits Idle + periodic SKP so the partner sees a healthy link, and leaves L0 on:
  //   - CONSEC_TS_REQUIRED TS1 windows from the partner (partner already in Recovery)
  //   - directed recovery_request
  //   - speed change needed
  //   - 8 consecutive RX errors
  //   - no valid symbol for 10 ms
  //-------------------------------------------------------
  task automatic run_l0(output ltssm_state_e next_state, output recovery_reason_e next_recovery_reason_out);
    int unsigned consec_rx_errors;
    int unsigned skp_send_counter;
    realtime     last_legit_rx_time;
    int unsigned ts_candidate_symbol_pos;
    bit          ts_candidate_is_ts1;
    int unsigned consec_recovery_ts1_cnt;

    localparam int unsigned SKP_INTERVAL_SYMBOLS  = 128;
    localparam int unsigned MAX_CONSEC_RX_ERRORS  = 8;
    localparam realtime     L0_IDLE_RX_TIMEOUT    = 10ms;

    `uvm_info(name, "Entering L0", UVM_MEDIUM)

    current_rate                  = current_speed;
    directed_speed_change         = 1'b0;
    changed_speed_recovery        = 1'b0;
    successful_speed_negotiation  = 1'b0;

    transfer_mode = (current_speed >= FLIT_MODE_MANDATORY_FROM_GEN)
                    ? FLIT_MODE : ep_agent_cfg_h.preferred_transfer_mode;

    consec_rx_errors         = 0;
    skp_send_counter         = 0;
    last_legit_rx_time       = $realtime;
    ts_candidate_symbol_pos  = 0;
    ts_candidate_is_ts1      = 1'b0;
    consec_recovery_ts1_cnt  = 0;

    fork
      forever begin
        skp_send_counter++;
        if (skp_send_counter >= SKP_INTERVAL_SYMBOLS) begin
          drive_skp();
          skp_send_counter = 0;
        end
        else begin
          drive_idle();
        end
      end
    join_none

    forever begin
      bit [7:0] rx_byte;
      bit       rx_is_k;
      bit       rx_valid;

      sample_one_symbol(rx_byte, rx_is_k, rx_valid);

      if (rx_valid) begin
        consec_rx_errors   = 0;
        last_legit_rx_time = $realtime;
      end
      else begin
        consec_rx_errors++;
      end

      // Partner-initiated Recovery: look for back-to-back TS1 ordered sets
      if (ts_candidate_symbol_pos == 0) begin
        if (rx_valid && rx_is_k && rx_byte == COM_SYMBOL) begin
          ts_candidate_symbol_pos = 1;
          ts_candidate_is_ts1     = 1'b1;
        end
      end
      else if (ts_candidate_symbol_pos == 1 && rx_valid && rx_is_k && rx_byte == SKP_SYMBOL) begin
        ts_candidate_symbol_pos = 0;   // COM+SKP is a SKP ordered set, not a TS
      end
      else begin
        if (ts_candidate_symbol_pos >= 6 && ts_candidate_symbol_pos <= 15) begin
          if (!(rx_valid && !rx_is_k && rx_byte == TS1_ID_BYTE)) ts_candidate_is_ts1 = 1'b0;
        end

        ts_candidate_symbol_pos++;

        if (ts_candidate_symbol_pos > 15) begin
          consec_recovery_ts1_cnt = ts_candidate_is_ts1 ? consec_recovery_ts1_cnt + 1 : 0;
          ts_candidate_symbol_pos = 0;

          if (consec_recovery_ts1_cnt >= CONSEC_TS_REQUIRED) begin
            `uvm_info(name, $sformatf("L0: %0d consecutive TS1 windows observed - partner left L0, following into Recovery",
                                       consec_recovery_ts1_cnt), UVM_LOW)
            disable fork;
            next_state               = RECOVERY_ST;
            next_recovery_reason_out = RECOVERY_REASON_PARTNER_INITIATED;
            return;
          end
        end
      end

      if (recovery_request) begin
        `uvm_info(name, "L0: directed Recovery request", UVM_LOW)
        recovery_request = 1'b0;
        disable fork;
        next_state               = RECOVERY_ST;
        next_recovery_reason_out = RECOVERY_REASON_DIRECTED;
        return;
      end

      if (current_speed != pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed)) begin
        directed_speed_change = 1'b1;
        `uvm_info(name, $sformatf("L0: directed_speed_change asserted at %s - exiting L0 instantaneously",
                                   current_speed.name()), UVM_LOW)
        disable fork;
        next_state               = RECOVERY_ST;
        next_recovery_reason_out = RECOVERY_REASON_SPEED_CHANGE;
        return;
      end

      if (consec_rx_errors >= MAX_CONSEC_RX_ERRORS) begin
        `uvm_warning(name, $sformatf("L0: %0d consecutive receive errors - entering Recovery", consec_rx_errors))
        disable fork;
        next_state               = RECOVERY_ST;
        next_recovery_reason_out = RECOVERY_REASON_ERROR_THRESHOLD;
        return;
      end

      if (($realtime - last_legit_rx_time) >= L0_IDLE_RX_TIMEOUT) begin
        `uvm_warning(name, "L0: no valid symbol received for too long - entering Recovery")
        disable fork;
        next_state               = RECOVERY_ST;
        next_recovery_reason_out = RECOVERY_REASON_IDLE_TIMEOUT;
        return;
      end
    end
  endtask : run_l0

  //-------------------------------------------------------
  //    RECOVERY (PCIe 6.0 spec 4.2.7.4, mirrors RC driver BFM)
  //-------------------------------------------------------

  //-------------------------------------------------------
  // Recovery timeout exits (PCIe 6.0 spec 4.2.7.4.1 / 4.2.7.4.4)
  //-------------------------------------------------------
  // RcvrLock after 24 ms: Speed if speed already changed in this Recovery or above 2.5 GT/s;
  // Configuration if TS with matching Link/Lane seen and no speed change pending; else Detect.
  function automatic void rcvrlock_timeout_exit(output ltssm_state_e next_state,
                                                 output recovery_substate_e next_recovery_substate,
                                                 output config_substate_e next_config_substate);
    next_recovery_substate = RECOVERY_RCVR_LOCK;
    next_config_substate   = CFG_LINKWIDTH_START;
    if (changed_speed_recovery || (current_speed > GEN1)) begin
      next_state             = RECOVERY_ST;
      next_recovery_substate = RECOVERY_SPEED;
    end
    else if (rcvrlock_saw_link_lane_match && !directed_speed_change) begin
      next_state = CONFIG_ST;
    end
    else begin
      next_state = DETECT_ST;
    end
  endfunction : rcvrlock_timeout_exit

  // RcvrCfg after 48 ms: Idle at 8 GT/s and above, Detect at 2.5/5.0 GT/s
  function automatic void rcvrcfg_timeout_exit(output ltssm_state_e next_state,
                                                output recovery_substate_e next_recovery_substate);
    next_recovery_substate = RECOVERY_RCVR_CFG;
    if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
      next_state             = RECOVERY_ST;
      next_recovery_substate = RECOVERY_IDLE;
    end
    else begin
      next_state = DETECT_ST;
    end
  endfunction : rcvrcfg_timeout_exit

  // -----------------------------------------------------------------------
  // Task: run_recovery_rcvr_lock
  // -----------------------------------------------------------------------
  task automatic run_recovery_rcvr_lock(output ltssm_state_e     next_state,
                                         output recovery_substate_e next_recovery_substate,
                                         output config_substate_e next_config_substate);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_rx_match_cnt;
    time                    start_time;
    bit                     lane_match;
    modified_ts_bytes_t     mod_tx_content;
    modified_ts_bytes_t     mod_rx_content;
    bit                     mod_rx_valid;
    bit                     tx_stop_requested;
    bit                     tx_stopped;
    bit                     eieos_aligned;

    current_recovery_substate = RECOVERY_RCVR_LOCK;
    `uvm_info(name, $sformatf("EP: Entering Recovery.RcvrLock at %s, speed_change=%0d",
                               current_speed.name(), directed_speed_change), UVM_MEDIUM)

    consec_rx_match_cnt = 0;
    start_time          = $time;
    next_config_substate = CFG_LINKWIDTH_START;
    rcvrlock_saw_link_lane_match = 1'b0;

    if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
      // EIEOS establishes 130-bit block alignment before TS Ordered Sets.
      // Both link partners transmit EIEOSQ and acquire RX alignment together.
      fork
        drive_128b130b_eieosq();
        wait_for_128b130b_eieos_alignment(eieos_aligned);
      join
      if (!eieos_aligned) begin
        rcvrlock_timeout_exit(next_state, next_recovery_substate, next_config_substate);
        return;
      end
      initialize_128b130b_scramblers();
      start_time = $time;

      mod_tx_content.id           = MOD_TS1_ID;
      mod_tx_content.link_number  = configured_link_number;
      mod_tx_content.lane_number  = PAD_SYMBOL;
      mod_tx_content.n_fts         = ep_agent_cfg_h.ntfs;
      mod_tx_content.data_rate_id = {directed_speed_change, 7'h3E};
      mod_tx_content.ec_byte       = EC_DONE;
      mod_tx_content.payload       = 8'h01;

      tx_stop_requested = 1'b0;
      tx_stopped = 1'b0;
      fork
        drive_128b130b_ts_until_stop(mod_tx_content, tx_stop_requested, tx_stopped);
      join_none

      // The EIEOS detector returns on the sampled final bit, while the first
      // TS header is driven on the following clock edge. Drain the stale
      // pre-edge RX sample before receive_128b130b_ts consumes the header.
      @(epCb);

      forever begin
        receive_128b130b_ts(mod_rx_content, mod_rx_valid);

        lane_match = (mod_rx_content.lane_number == configured_lane_number[0]);
        if (mod_rx_valid && mod_rx_content.link_number == configured_link_number && lane_match)
          rcvrlock_saw_link_lane_match = 1'b1;

        if (mod_rx_valid &&
            (mod_rx_content.id == MOD_TS1_ID || mod_rx_content.id == MOD_TS2_ID) &&
            mod_rx_content.data_rate_id[7] == directed_speed_change &&
            mod_rx_content.link_number == configured_link_number &&
            lane_match) begin
          consec_rx_match_cnt++;
        end
        else begin
          consec_rx_match_cnt = 0;
        end

        if (consec_rx_match_cnt >= CONSEC_TS_COUNT) begin
          `uvm_info(name, "EP: Recovery.RcvrLock (128b/130b TS) complete -> RcvrCfg", UVM_HIGH)
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          next_state = RECOVERY_ST;
          if ((current_speed >= EQ_REQUIRED_MIN_GEN) && !equalization_done_this_speed) begin
            `uvm_info(name, "EP: Recovery.RcvrLock complete - entering Upstream Equalization Phase 0", UVM_HIGH)
            next_recovery_substate = RECOVERY_EQ_PHASE0;
          end
          else begin
            next_recovery_substate = RECOVERY_RCVR_CFG;
          end
          return;
        end

        if (($time - start_time) >= (RECOVERY_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "EP: Recovery.RcvrLock 24 ms timeout - exit per spec");
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          rcvrlock_timeout_exit(next_state, next_recovery_substate, next_config_substate);
          return;
        end
      end
    end
    else begin
      fork
        forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                          directed_speed_change,
                          ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                          ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                          ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset,
                          1'b1);
      join_none

      forever begin
        receive_ts(rx_bytes, rx_lane_number, rx_valid);

        lane_match = 1'b1;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) lane_match = 1'b0;

        if (rx_valid && rx_bytes.sym1_link_number == configured_link_number && lane_match)
          rcvrlock_saw_link_lane_match = 1'b1;

        if (rx_valid &&
            (rx_bytes.sym6_15_identifier[0] == TS1_ID_BYTE ||
             rx_bytes.sym6_15_identifier[0] == TS2_ID_BYTE) &&
            rx_bytes.sym4_data_rate_id[7] == directed_speed_change &&
            rx_bytes.sym1_link_number == configured_link_number &&
            lane_match) begin
          consec_rx_match_cnt++;
        end
        else begin
          consec_rx_match_cnt = 0;
        end

        if (consec_rx_match_cnt >= CONSEC_TS_COUNT) begin
          `uvm_info(name, "EP: Recovery.RcvrLock complete -> RcvrCfg", UVM_HIGH)
          disable fork;
          next_state             = RECOVERY_ST;
          next_recovery_substate = RECOVERY_RCVR_CFG;
          return;
        end

        if (($time - start_time) >= (RECOVERY_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "EP: Recovery.RcvrLock 24 ms timeout - exit per spec");
          disable fork;
          rcvrlock_timeout_exit(next_state, next_recovery_substate, next_config_substate);
          return;
        end
      end
    end
  endtask : run_recovery_rcvr_lock

  // -----------------------------------------------------------------------
  // Task: run_recovery_rcvr_cfg
  // -----------------------------------------------------------------------
  task automatic run_recovery_rcvr_cfg(output ltssm_state_e      next_state,
                                        output recovery_substate_e next_recovery_substate);
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_ts2_cnt;
    time                    start_time;
    bit                     need_another_speed_step;
    bit                     lane_match;
    modified_ts_bytes_t     mod_tx_content;
    modified_ts_bytes_t     mod_rx_content;
    bit                     mod_rx_valid;
    bit                     tx_stop_requested;
    bit                     tx_stopped;

    current_recovery_substate = RECOVERY_RCVR_CFG;
    `uvm_info(name, $sformatf("EP: Entering Recovery.RcvrCfg at %s, speed_change=%0d",
                               current_speed.name(), directed_speed_change), UVM_MEDIUM)

    consec_ts2_cnt = 0;
    start_time     = $time;

    if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
      mod_tx_content.id           = MOD_TS2_ID;
      mod_tx_content.link_number  = configured_link_number;
      mod_tx_content.lane_number  = PAD_SYMBOL;
      mod_tx_content.n_fts         = ep_agent_cfg_h.ntfs;
      mod_tx_content.data_rate_id = {directed_speed_change, 7'h3E};
      mod_tx_content.ec_byte       = EC_DONE;
      mod_tx_content.payload       = 8'h01;

      tx_stop_requested = 1'b0;
      tx_stopped = 1'b0;
      fork
        drive_128b130b_ts_until_stop(mod_tx_content, tx_stop_requested, tx_stopped);
      join_none

      forever begin
        receive_128b130b_ts(mod_rx_content, mod_rx_valid);
        lane_match = (mod_rx_content.lane_number == configured_lane_number[0]);

        if (mod_rx_valid && mod_rx_content.id == MOD_TS2_ID &&
            mod_rx_content.data_rate_id[7] == directed_speed_change &&
            mod_rx_content.link_number == configured_link_number &&
            lane_match) begin
          consec_ts2_cnt++;
        end
        else begin
          consec_ts2_cnt = 0;
        end

        if (consec_ts2_cnt >= CONSEC_TS_COUNT) begin
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          // Continue TS2 transmission so a later-entering partner can collect
          // its required consecutive TS2 set.
          repeat (16) drive_128b130b_ts(mod_tx_content);
          need_another_speed_step = (current_speed != pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed));
          if (need_another_speed_step) begin
            `uvm_info(name, "EP: Recovery.RcvrCfg (128b/130b TS) -> Speed", UVM_HIGH)
            next_recovery_substate = RECOVERY_SPEED;
          end
          else begin
            `uvm_info(name, "EP: Recovery.RcvrCfg (128b/130b TS) -> Idle", UVM_HIGH)
            next_recovery_substate = RECOVERY_IDLE;
          end
          next_state = RECOVERY_ST;
          return;
        end

        if (($time - start_time) >= (RCVRCFG_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "EP: Recovery.RcvrCfg 48 ms timeout - exit per spec");
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          rcvrcfg_timeout_exit(next_state, next_recovery_substate);
          return;
        end
      end
    end
    else begin
      fork
        forever drive_ts(OS_TS2, configured_link_number, PAD_SYMBOL,
                          directed_speed_change,
                          ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                          ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                          ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset,
                          1'b1);
      join_none

      forever begin
        receive_ts(rx_bytes, rx_lane_number, rx_valid);

        lane_match = 1'b1;
        for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) lane_match = 1'b0;

        if (rx_valid && rx_bytes.sym6_15_identifier[0] == TS2_ID_BYTE &&
            rx_bytes.sym4_data_rate_id[7] == directed_speed_change &&
            rx_bytes.sym1_link_number == configured_link_number &&
            lane_match) begin
          consec_ts2_cnt++;
        end
        else begin
          consec_ts2_cnt = 0;
        end

        if (consec_ts2_cnt >= CONSEC_TS_COUNT) begin
          disable fork;
          // Spec 4.2.7.4.4: keep sending TS2 after receiving 8, so the partner (which may
          // have started RcvrCfg later) also sees 8 consecutive TS2
          repeat (16)
            drive_ts(OS_TS2, configured_link_number, PAD_SYMBOL,
                     directed_speed_change,
                     ep_agent_cfg_h.default_autonomous_change, ep_agent_cfg_h.default_elbc,
                     ep_agent_cfg_h.default_no_scrambling, ep_agent_cfg_h.default_loopback,
                     ep_agent_cfg_h.default_disable_link, ep_agent_cfg_h.default_hot_reset,
                     1'b1);
          need_another_speed_step = (current_speed != pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed));

          if (need_another_speed_step) begin
            `uvm_info(name, "EP: Recovery.RcvrCfg -> Speed", UVM_HIGH)
            next_state             = RECOVERY_ST;
            next_recovery_substate = RECOVERY_SPEED;
          end
          else begin
            `uvm_info(name, "EP: Recovery.RcvrCfg -> Idle", UVM_HIGH)
            next_state             = RECOVERY_ST;
            next_recovery_substate = RECOVERY_IDLE;
          end
          return;
        end

        if (($time - start_time) >= (RCVRCFG_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "EP: Recovery.RcvrCfg 48 ms timeout - exit per spec");
          disable fork;
          rcvrcfg_timeout_exit(next_state, next_recovery_substate);
          return;
        end
      end
    end
  endtask : run_recovery_rcvr_cfg

  // -----------------------------------------------------------------------
  // Recovery.Speed support: transmit the EIOS sequence using the encoding
  // active on entry, then model the partner's Electrical Idle on the RX pins.
  // The digital PHY model represents Electrical Idle as P=N=0.
  // -----------------------------------------------------------------------
  task automatic drive_recovery_eiosq();
    bit [9:0] encoded [0:PCIE_MAX_LANES-1];
    int unsigned eios_count;

    if (current_speed <= GEN2) begin
      // 8b/10b: one EIOS at 2.5 GT/s; two consecutive EIOS at 5.0 GT/s.
      eios_count = (current_speed == GEN2) ? 2 : 1;
      repeat (eios_count) begin
        for (int sym = 0; sym < 4; sym++) begin
          for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
            encoded[lane] = encode_8b10b_symbol(
              (sym == 0) ? COM_SYMBOL : IDL_SYM,
              1'b1, lane_disparity[lane]);
            lane_disparity[lane] = next_running_disparity(encoded[lane], lane_disparity[lane]);
          end
          for (int b = 0; b < 10; b++) begin
            logic [PCIE_MAX_LANES-1:0] p_bits, n_bits;
            @(epCb);
            p_bits = '0;
            n_bits = '0;
            for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
              p_bits[lane] = encoded[lane][b];
              n_bits[lane] = ~encoded[lane][b];
            end
            epCb.TX_P <= p_bits;
            epCb.TX_N <= n_bits;
          end
        end
      end
    end
    else begin
      // 128b/130b EIOS is an Ordered Set Block: Sync Header 01b + 16 x 66h.
      // Use the common block serializer so EIOS and later TS blocks share bit ordering.
      bit [127:0] eios_payload;
      eios_payload = {16{8'h66}};
      drive_128b130b_block(eios_payload, 1'b1);
    end
  endtask : drive_recovery_eiosq

  task automatic enter_recovery_electrical_idle(output bit partner_idle_seen);
    time idle_wait_start;
    bit all_lanes_idle;

    // The final EIOS symbol/block must remain on the pins for a full UI.
    // Move to Electrical Idle on the following clock edge; assigning idle
    // in the same time slot as the final EIOS bit could truncate that bit.
    @(epCb);

    // Assert the modeled Electrical Idle state after the complete EIOSQ.
    epCb.TX_P <= '0;
    epCb.TX_N <= '0;
    partner_idle_seen = 1'b0;
    idle_wait_start = $time;

    // The top-level directly cross-connects partner TX to local RX. Require
    // P=N=0 on every configured lane before permitting the logical rate change.
    do begin
      @( epCb );
      all_lanes_idle = 1'b1;
      for (int lane = 0; lane < ep_agent_cfg_h.active_lanes; lane++) begin
        if ((epCb.RX_P[lane] !== 1'b0) || (epCb.RX_N[lane] !== 1'b0))
          all_lanes_idle = 1'b0;
      end
      if (all_lanes_idle) partner_idle_seen = 1'b1;
    end while (!partner_idle_seen && (($time - idle_wait_start) < (RECOVERY_TIMEOUT_MS * 1ms)));

    if (!partner_idle_seen) begin
      `uvm_error(name, "Recovery.Speed: partner did not enter Electrical Idle before timeout")
      return;
    end

    // Project-level timing abstraction: retain Electrical Idle for the
    // minimum Recovery.Speed hold interval before changing the logical rate.
    #800ns;
  endtask : enter_recovery_electrical_idle

  // -----------------------------------------------------------------------
  // Task: run_recovery_speed
  // -----------------------------------------------------------------------
  task automatic run_recovery_speed(output ltssm_state_e      next_state,
                                     output recovery_substate_e next_recovery_substate);
    int unsigned seq_idx;
    bit found_idx;
    bit partner_idle_seen;
    pcie_gen_e requested_speed;

    current_recovery_substate = RECOVERY_SPEED;
    `uvm_info(name, $sformatf("EP: Entering Recovery.Speed (%s)", current_speed.name()), UVM_MEDIUM)

    requested_speed = current_speed;
    found_idx = 1'b0;
    for (int i = 0; i < $size(SPEED_UPGRADE_SEQUENCE); i++) begin
      if (SPEED_UPGRADE_SEQUENCE[i] == current_speed) begin
        seq_idx = i;
        found_idx = 1'b1;
      end
    end
    if (found_idx && ((seq_idx + 1) < $size(SPEED_UPGRADE_SEQUENCE)) &&
        (SPEED_UPGRADE_SEQUENCE[seq_idx+1] <= GEN5) &&
        (current_speed < pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed)))
      requested_speed = SPEED_UPGRADE_SEQUENCE[seq_idx+1];

    // Do not report success until partner Electrical Idle and the rate change complete.
    successful_speed_negotiation = 1'b0;
    drive_recovery_eiosq();
    enter_recovery_electrical_idle(partner_idle_seen);
    if (!partner_idle_seen) begin
      `uvm_error(name, "EP: Recovery.Speed Electrical Idle handshake failed")
      next_state = DETECT_ST;
      next_recovery_substate = RECOVERY_RCVR_LOCK;
      return;
    end

    changed_speed_recovery = (requested_speed != current_speed);
    current_speed = requested_speed;
    current_rate = current_speed;
    directed_speed_change = (current_speed < pcie_phy_effective_target(ep_agent_cfg_h.target_link_speed));
    if (changed_speed_recovery) equalization_done_this_speed = 1'b0;
    symbol_lock_acquired = 1'b0;
    successful_speed_negotiation = 1'b1;

    `uvm_info(name, $sformatf("EP: Recovery.Speed rate switched to %s -> RcvrLock", current_speed.name()), UVM_LOW)
    next_state = RECOVERY_ST;
    next_recovery_substate = RECOVERY_RCVR_LOCK;
  endtask : run_recovery_speed

  // -----------------------------------------------------------------------
  // Task: run_recovery_eq_phase0
  // -----------------------------------------------------------------------
  task automatic run_recovery_eq_phase0(output ltssm_state_e      next_state,
                                         output recovery_substate_e next_recovery_substate);
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    int unsigned        rx_debug_count;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    current_recovery_substate = RECOVERY_EQ_PHASE0;
    `uvm_info(name, "EP: Entering Recovery.EQ Phase 0 (receive RC preset, echo back)", UVM_MEDIUM)

    consec_match_cnt = 0;
    rx_debug_count   = 0;
    start_time       = $time;
    negotiated_tx_preset = 8'h00; 

 
    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = ep_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE0_1;
    tx_content.payload       = negotiated_tx_preset; 

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    // Drop the pre-edge sample at the LTSSM substate boundary before parsing
    // the first block from the newly started equalization stream.
    @(epCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      if (rx_debug_count < 4) begin
        `uvm_info(name, $sformatf("EP EQ0 RX DBG #%0d valid=%0b id=%02h ec=%02h link=%02h lane=%02h rate=%02h payload=%02h",
                                  rx_debug_count, rx_valid, rx_content.id, rx_content.ec_byte,
                                  rx_content.link_number, rx_content.lane_number,
                                  rx_content.data_rate_id, rx_content.payload), UVM_LOW)
        rx_debug_count++;
      end

      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE0_1 &&
          rx_content.link_number == configured_link_number) begin

 
        if (negotiated_tx_preset != rx_content.payload) begin
          negotiated_tx_preset = rx_content.payload;
          tx_content.payload   = negotiated_tx_preset;
          `uvm_info(name, $sformatf("EP: EQ Phase 0 - latched RC preset 0x%0h, now echoing",
                                     negotiated_tx_preset), UVM_HIGH)
          consec_match_cnt = 0;
        end
        else begin
          consec_match_cnt++;
        end
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_REQUIRED) begin
        `uvm_info(name, "EP: EQ Phase 0 complete -> Phase 1", UVM_HIGH)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_EQ_PHASE1;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_EP, EQ_PHASE0, current_speed) * 1ms)) begin
        `uvm_warning(name, "EP: EQ Phase 0 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase0

  // -----------------------------------------------------------------------
  // Task: run_recovery_eq_phase1
  // -----------------------------------------------------------------------
  task automatic run_recovery_eq_phase1(output ltssm_state_e      next_state,
                                         output recovery_substate_e next_recovery_substate);
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    current_recovery_substate = RECOVERY_EQ_PHASE1;
    `uvm_info(name, "EP: Entering Recovery.EQ Phase 1 (FS/LF exchange)", UVM_MEDIUM)

    consec_match_cnt = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = ep_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE0_1;
    tx_content.payload       = 8'h04;

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    @(epCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE2 &&
          rx_content.link_number == configured_link_number) begin
        consec_match_cnt++;
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_COUNT) begin
        `uvm_info(name, "EP: EQ Phase 1 complete -> Phase 2", UVM_HIGH)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_EQ_PHASE2;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_EP, EQ_PHASE1, current_speed) * 1ms)) begin
        `uvm_warning(name, "EP: EQ Phase 1 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase1

  // -----------------------------------------------------------------------
  // Task: run_recovery_eq_phase2
  // -----------------------------------------------------------------------
  task automatic run_recovery_eq_phase2(output ltssm_state_e      next_state,
                                         output recovery_substate_e next_recovery_substate);
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    current_recovery_substate = RECOVERY_EQ_PHASE2;
    `uvm_info(name, "EP: Entering Recovery.EQ Phase 2 (RC adjusts EP Tx coeff)", UVM_MEDIUM)

    consec_match_cnt = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = ep_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE2;
    tx_content.payload       = 8'h07;

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    @(epCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE3 &&
          rx_content.link_number == configured_link_number) begin
        consec_match_cnt++;
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_COUNT) begin
        `uvm_info(name, "EP: EQ Phase 2 complete -> Phase 3", UVM_HIGH)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_EQ_PHASE3;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_EP, EQ_PHASE2, current_speed) * 1ms)) begin
        `uvm_warning(name, "EP: EQ Phase 2 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase2

  // -----------------------------------------------------------------------
  // Task: run_recovery_eq_phase3
  // -----------------------------------------------------------------------
  task automatic run_recovery_eq_phase3(output ltssm_state_e      next_state,
                                         output recovery_substate_e next_recovery_substate);
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    current_recovery_substate = RECOVERY_EQ_PHASE3;
    `uvm_info(name, "EP: Entering Recovery.EQ Phase 3 (EP adjusts RC Tx coeff)", UVM_MEDIUM)

    consec_match_cnt = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = ep_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE3;
    tx_content.payload       = 8'h09;

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    @(epCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE3 &&
          rx_content.link_number == configured_link_number) begin
        consec_match_cnt++;
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_COUNT) begin
        `uvm_info(name, "EP: EQ Phase 3 complete - EQUALIZATION DONE -> RcvrLock", UVM_LOW)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        equalization_done_this_speed = 1'b1;
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_RCVR_LOCK;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_EP, EQ_PHASE3, current_speed) * 1ms)) begin
        `uvm_warning(name, "EP: EQ Phase 3 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase3

  // -----------------------------------------------------------------------
  // Task: run_recovery_idle
  // -----------------------------------------------------------------------
  task automatic run_recovery_idle(output ltssm_state_e next_state,
                                    output recovery_substate_e next_recovery_substate);
    bit [7:0]    rx_byte [0:PCIE_MAX_LANES-1];
    bit          rx_ok   [0:PCIE_MAX_LANES-1];
    bit          all_lanes_idle;
    int unsigned consec_idle_cnt;
    int unsigned idle_attempt_cnt;
    int unsigned local_idle_tx_count;

    current_recovery_substate = RECOVERY_IDLE;
    `uvm_info(name, "EP: Entering Recovery.Idle", UVM_MEDIUM)

    consec_idle_cnt     = 0;
    idle_attempt_cnt     = 0;
    local_idle_tx_count  = 0;

    fork
      forever begin
        drive_idle();
        local_idle_tx_count++;
      end
    join_none

    forever begin
      receive_idle(rx_byte, rx_ok);
      idle_attempt_cnt++;

      all_lanes_idle = 1'b1;
      for (int l = 0; l < ep_agent_cfg_h.active_lanes; l++)
        if (!(rx_ok[l] && (rx_byte[l] == IDLE_SYMBOL))) all_lanes_idle = 1'b0;

      consec_idle_cnt = all_lanes_idle ? consec_idle_cnt + 1 : 0;

      if ((consec_idle_cnt >= MIN_IDLE_RX) && (local_idle_tx_count >= MIN_IDLE_TX)) begin
        `uvm_info(name, "EP: Recovery.Idle complete -> L0", UVM_LOW)
        disable fork;
        next_state             = L0_ST;
        next_recovery_substate = RECOVERY_IDLE;

        return;
      end

      if (idle_attempt_cnt >= ep_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_warning(name, "EP: Recovery.Idle timeout -> Recovery.RcvrLock (spec 4.2.7.4.5)")
        disable fork;
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_RCVR_LOCK;
        return;
      end
    end
  endtask : run_recovery_idle

endinterface : pcie_phy_ep_driver_bfm

`endif
