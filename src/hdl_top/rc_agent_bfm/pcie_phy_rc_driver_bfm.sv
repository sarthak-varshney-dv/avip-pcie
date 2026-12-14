`ifndef PCIE_PHY_RC_DRIVER_BFM_INCLUDED_
`define PCIE_PHY_RC_DRIVER_BFM_INCLUDED_

//-------------------------------------------------------
// Importing global package
//-------------------------------------------------------
import pcie_phy_pkg::*;


interface pcie_phy_rc_driver_bfm(input  logic pclk,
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
  import pcie_phy_pkg::*;
  import pcie_phy_rc_pkg::*;

  string name = "PCIE_PHY_RC_DRIVER_BFM";


  //RC configuration
  pcie_phy_rc_agent_config rc_agent_cfg_h;

  initial begin
    `uvm_info(name, $sformatf(name), UVM_LOW)
  end


  clocking rcCb @(posedge pclk);
    default input #1step output #0;
    output TX_P, TX_N;
    input  RX_P, RX_N, preset_n;
  endclocking

  //-------------------------------------------------------
  // Local TX-side variable
  //-------------------------------------------------------
  pcie_gen_e   current_speed;
  data_transfer_mode_e transfer_mode; //resolved once at L0 entry - see run_l0()

  // speed-change bookkeeping - RC decides when to climb, EP just follows
  bit        directed_speed_change;
  pcie_gen_e current_rate;
  bit        changed_speed_recovery;
  bit        successful_speed_negotiation;

  bit [7:0]    configured_link_number;
  bit [7:0]    configured_lane_number [0:PCIE_MAX_LANES-1];
  int unsigned ts1_tx_count;
  int unsigned ts2_tx_count_complete;
  int unsigned idle_tx_count;

  //Each active lane's OWN running disparity for its 8b/10b encoder - a per-lane property,
  running_disparity_e lane_disparity [0:PCIE_MAX_LANES-1];

  //Each active lane's OWN running disparity for its 8b/10b DECODER (RX side).
  running_disparity_e rx_lane_disparity [0:PCIE_MAX_LANES-1];

  // Independent Gen3-Gen5 scrambler/descrambler state per lane.
  bit [22:0] tx_128b130b_lfsr [0:PCIE_MAX_LANES-1];
  bit [22:0] rx_128b130b_lfsr [0:PCIE_MAX_LANES-1];

  // symbol alignment, once found, stays valid until reset() - lane 0 is enough
  // since all lanes are driven in lockstep
  bit symbol_lock_acquired;

  // counts back-to-back bad decodes - forces a re-lock if alignment quietly breaks
  int unsigned consec_invalid_rx_count;
  localparam int unsigned MAX_CONSEC_INVALID_RX = 3;

  // L0 TX queues - no sequencer hookup yet, push data via push_tlp/push_dllp/push_flit_payload
  typedef bit [7:0] byte_queue_t [$];
  typedef bit [7:0] flit_payload_t [0:FLIT_TLP_PAYLOAD_BYTES-1];

  byte_queue_t    tlp_tx_queue  [$];
  byte_queue_t    dllp_tx_queue [$];
  flit_payload_t  flit_tx_queue [$];

  // current/next LTSSM state tracking
  ltssm_state_e      current_state;
  ltssm_state_e      next_state;
  recovery_reason_e  next_recovery_reason;
  recovery_substate_e current_recovery_substate;
  recovery_substate_e next_recovery_substate;

  // set once equalization completes at the current speed - a later speed bump
  // clears this so equalization gets redone
  bit equalization_done_this_speed;

  // Tx preset RC picks for Phase 0 - kept at interface scope so the RX check
  // can compare against what we actually sent
  bit [7:0] negotiated_tx_preset;
  detect_substate_e  current_detect_substate;
  detect_substate_e  next_detect_substate;
  polling_substate_e current_polling_substate;
  polling_substate_e next_polling_substate;
  config_substate_e  current_config_substate;
  config_substate_e  next_config_substate;

  //RX-side match/count tracking, referenced by Polling/Linkwidth/Idle tasks
  int unsigned ts1_rx_count;
  int unsigned ts2_rx_count;
  int unsigned idle_rx_count;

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
    rcCb.TX_P           <= '0;
    rcCb.TX_N           <= '0;
    foreach (configured_lane_number[l]) configured_lane_number[l] = PAD_SYMBOL;
    foreach (lane_disparity[l]) lane_disparity[l] = rc_agent_cfg_h.initial_disparity;
    foreach (rx_lane_disparity[l]) rx_lane_disparity[l] = rc_agent_cfg_h.initial_disparity;
    configured_link_number = PAD_SYMBOL;
    current_speed          = GEN1;
    ts1_tx_count             = 0;
    ts2_tx_count_complete    = 0;
    idle_tx_count            = 0;
    ts1_rx_count             = 0;
    ts2_rx_count             = 0;
    idle_rx_count            = 0;
    symbol_lock_acquired     = 1'b0;
    consec_invalid_rx_count  = 0;
    rc_ready_polling_config   = 1'b0;
    rc_ready_linkwidth_start  = 1'b0;
    rc_ready_linkwidth_accept = 1'b0;
    rc_ready_lanenum_wait     = 1'b0;
    rc_ready_lanenum_accept   = 1'b0;
    rc_ready_complete         = 1'b0;
    rc_ready_idle             = 1'b0;
    tlp_tx_queue.delete();
    equalization_done_this_speed = 1'b0;
    dllp_tx_queue.delete();
    flit_tx_queue.delete();
  endtask : default_values

  //-------------------------------------------------------
  // Function: encode_8b10b_symbol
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
        IDL_SYM:    encode_8b10b_symbol = (cur_rd == RD_MINUS) ? K_IDL_N : K_IDL_P;
        default:    encode_8b10b_symbol = (cur_rd == RD_MINUS) ? D_NEG_DISP[byte_val]
                                                                 : D_POS_DISP[byte_val];
      endcase
    end
    else begin
      encode_8b10b_symbol = (cur_rd == RD_MINUS) ? D_NEG_DISP[byte_val] : D_POS_DISP[byte_val];
    end
  endfunction : encode_8b10b_symbol

  //-------------------------------------------------------
  // Function: decode_8b10b_symbol
  //-------------------------------------------------------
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
    else if (encoded_symbol inside {K_IDL_P, K_IDL_N}) begin
      byte_val = IDL_SYM; is_k_code = 1'b1;
    end
    else begin
      bit found;
      found = 1'b0;
      for (int b = 0; b < 256; b++) begin
        if (D_POS_DISP[b] == encoded_symbol || D_NEG_DISP[b] == encoded_symbol) begin
          byte_val = b[7:0];
          found    = 1'b1;
          break;
        end
      end
      if (!found) begin
        byte_val = '0;
        valid    = 1'b0;
      end
    end
  endfunction : decode_8b10b_symbol

  //-------------------------------------------------------
  // Function: next_running_disparity
  //-------------------------------------------------------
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

  //-------------------------------------------------------
  // Task: build_ts_bytes
  //-------------------------------------------------------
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
    sym4.speed_32gts         = (pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed) >= GEN5);
    sym4.speed_16gts         = (pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed) >= GEN4);
    sym4.speed_8gts          = (pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed) >= GEN3);
    sym4.speed_5gts          = (pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed) >= GEN2);
    sym4.speed_2p5gts        = 1'b1;
    sym4.flit_mode_supported = rc_agent_cfg_h.flit_mode_capable;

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
    bytes.sym3_n_fts         = rc_agent_cfg_h.ntfs;
    bytes.sym4_data_rate_id  = sym4;
    bytes.sym5_training_ctrl = sym5;
    foreach (bytes.sym6_15_identifier[i]) begin
      bytes.sym6_15_identifier[i] = id_byte;
    end
  endtask : build_ts_bytes

  //-------------------------------------------------------
  // Task: drive_ts
  //-------------------------------------------------------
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

    sym_array[0] = bytes.sym0_com;           is_k_array[0] = 1'b1;
    sym_array[1] = bytes.sym1_link_number;   is_k_array[1] = 1'b0;
    sym_array[3] = bytes.sym3_n_fts;         is_k_array[3] = 1'b0;
    sym_array[4] = bytes.sym4_data_rate_id;  is_k_array[4] = 1'b0;
    sym_array[5] = bytes.sym5_training_ctrl; is_k_array[5] = 1'b0;
    for (int i = 0; i < 10; i++) begin
      sym_array[6+i] = bytes.sym6_15_identifier[i];
      is_k_array[6+i] = 1'b0;
    end

    for (int s = 0; s < TS_OS_LENGTH; s++) begin
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
        bit [7:0] this_byte;
        this_byte = (s == 2) ? (lane_no_per_lane ? configured_lane_number[l] : lane_no)
                              : sym_array[s];
        encoded[l] = encode_8b10b_symbol(this_byte, is_k_array[s], lane_disparity[l]);
        lane_disparity[l] = next_running_disparity(encoded[l], lane_disparity[l]);
      end

      for (int b = 0; b < 10; b++) begin
        logic [PCIE_MAX_LANES-1:0] tx_p_bits, tx_n_bits;
        @(rcCb);
        tx_p_bits = '0;
        tx_n_bits = '0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
          if (encoded[l][b]) begin
            tx_p_bits[l] = 1'b1;
            tx_n_bits[l] = 1'b0;
          end
          else begin
            tx_p_bits[l] = 1'b0;
            tx_n_bits[l] = 1'b1;
          end
        end
        rcCb.TX_P <= tx_p_bits;
        rcCb.TX_N <= tx_n_bits;
      end
    end
  endtask : drive_ts

  //-------------------------------------------------------
  // Task: acquire_symbol_lock
  //-------------------------------------------------------
  task automatic acquire_symbol_lock(output bit [9:0] locked_code [0:PCIE_MAX_LANES-1],
                                      output bit       found);
    bit [9:0]    window [0:PCIE_MAX_LANES-1];
    int unsigned edges_searched;

    //Bounded search - was an unbounded forever loop, which could hang the simulation
    //indefinitely if the partner's content genuinely never produces a decodable COM.
    localparam int unsigned MAX_LOCK_SEARCH_EDGES = 2000;

    foreach (window[l]) window[l] = '0;
    found          = 1'b0;
    edges_searched = 0;

    while (edges_searched < MAX_LOCK_SEARCH_EDGES) begin
      @(rcCb);
      edges_searched++;
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
        window[l] = {rcCb.RX_P[l], window[l][9:1]};

      if (window[0] inside {K_COM_P, K_COM_N}) begin
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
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

  // same idea as acquire_symbol_lock, but for Idle phases - Configuration.Idle
  // and Recovery.Idle never send a COM, so searching for one there can never
  // succeed. Searches for IDLE_SYMBOL's own known bit pattern instead.
  task automatic acquire_idle_symbol_lock(output bit [9:0] locked_code [0:PCIE_MAX_LANES-1],
                                           output bit       found);
    bit [9:0]    window [0:PCIE_MAX_LANES-1];
    int unsigned edges_searched;
    localparam int unsigned MAX_LOCK_SEARCH_EDGES = 2000;

    foreach (window[l]) window[l] = '0;
    found          = 1'b0;
    edges_searched = 0;

    while (edges_searched < MAX_LOCK_SEARCH_EDGES) begin
      @(rcCb);
      edges_searched++;
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
        window[l] = {rcCb.RX_P[l], window[l][9:1]};

      if (window[0] == D_NEG_DISP[IDLE_SYMBOL] || window[0] == D_POS_DISP[IDLE_SYMBOL]) begin
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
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
      @(rcCb);
    end
  endtask : wait_for_partner_ready

  //-------------------------------------------------------
  // Task: receive_ts
  //-------------------------------------------------------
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

      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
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

      for (int b = 0; b < 10; b++) begin
        @(rcCb);
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          rx_encoded[l][b] = rcCb.RX_P[l];
      end

      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
        bit [7:0] decoded_byte;
        bit       decoded_is_k;
        bit       decoded_valid;

        decode_8b10b_symbol(rx_encoded[l], rx_lane_disparity[l],
                             decoded_byte, decoded_is_k, decoded_valid);
        rx_lane_disparity[l] = next_running_disparity(rx_encoded[l], rx_lane_disparity[l]);
        if (!decoded_valid) valid = 1'b0;

        if (s == 2) begin
          rx_lane_number[l] = decoded_byte;
        end
        else if (l == 0) begin
          sym_array[s]  = decoded_byte;
          is_k_array[s] = decoded_is_k;
        end
      end
    end

    bytes.sym0_com           = sym_array[0];
    bytes.sym1_link_number   = sym_array[1];
    bytes.sym2_lane_number   = rx_lane_number[0];
    bytes.sym3_n_fts         = sym_array[3];
    bytes.sym4_data_rate_id  = sym4_data_rate_t'(sym_array[4]);
    bytes.sym5_training_ctrl = sym5_training_ctrl_t'(sym_array[5]);
    for (int i = 0; i < 10; i++) bytes.sym6_15_identifier[i] = sym_array[6+i];

    if (sym_array[0] != COM_SYMBOL || !is_k_array[0]) valid = 1'b0;

    //Self-healing: sustained invalid decoding means the phase is genuinely broken - force a
    //fresh comma-search on the NEXT call rather than staying wrong forever.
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
      @(rcCb);
      begin
        logic [PCIE_MAX_LANES-1:0] p_bits, n_bits;
        p_bits = '0;
        n_bits = '0;
        for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
          p_bits[lane] = tx_bit;
          n_bits[lane] = ~tx_bit;
        end
        rcCb.TX_P <= p_bits;
        rcCb.TX_N <= n_bits;
      end
    end
  endtask : drive_128b130b_block

  // Receive one aligned block from every active lane. This functional model
  // assumes zero lane skew; it does not implement an elastic deskew buffer.
  task automatic receive_128b130b_block(output bit [127:0] payload [0:PCIE_MAX_LANES-1],
                                          output bit ordered_set_block,
                                          output bit valid);
    bit [PCIE_MAX_LANES-1:0] h0, h1;
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) payload[lane] = '0;
    valid = 1'b1;
    @rcCb; h0 = rcCb.RX_P;
    @rcCb; h1 = rcCb.RX_P;
    if ((h0[0] === 1'b1) && (h1[0] === 1'b0)) ordered_set_block = 1'b1;
    else if ((h0[0] === 1'b0) && (h1[0] === 1'b1)) ordered_set_block = 1'b0;
    else begin ordered_set_block = 1'b0; valid = 1'b0; end
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
      if (!((h0[lane] === 1'b1 && h1[lane] === 1'b0) ||
            (h0[lane] === 1'b0 && h1[lane] === 1'b1))) valid = 1'b0;
      if ((h0[lane] !== h0[0]) || (h1[lane] !== h1[0])) valid = 1'b0;
    end
    for (int bit_idx = 0; bit_idx < 128; bit_idx++) begin
      logic [PCIE_MAX_LANES-1:0] sampled;
      @rcCb; sampled = rcCb.RX_P;
      for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++)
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
      @rcCb;
      all_match=1'b1;
      for (int lane=0; lane<rc_agent_cfg_h.active_lanes; lane++) begin
        window[lane]={window[lane][128:0], rcCb.RX_P[lane]};
        if (window[lane]!=expected) all_match=1'b0;
      end
      all_lanes_aligned=all_match;
    end
    if (!all_lanes_aligned) begin
      `uvm_error(name,"128b/130b EIEOS alignment timeout or lane skew on active lanes")
      return;
    end
    if (current_speed==GEN5) begin
      for (int lane=0; lane<rc_agent_cfg_h.active_lanes; lane++) window[lane]='0;
      repeat (130) begin
        @rcCb;
        for (int lane=0; lane<rc_agent_cfg_h.active_lanes; lane++)
          window[lane]={window[lane][128:0], rcCb.RX_P[lane]};
      end
      for (int lane=0; lane<rc_agent_cfg_h.active_lanes; lane++) begin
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
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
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
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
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
      @(rcCb);
      begin
        logic [PCIE_MAX_LANES-1:0] p_bits, n_bits;
        p_bits = '0;
        n_bits = '0;
        for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
          if (bit_idx == 0) tx_bit = 1'b1;       // Ordered-Set Header H0
          else if (bit_idx == 1) tx_bit = 1'b0;  // Ordered-Set Header H1
          else tx_bit = lane_payload[lane][bit_idx-2];
          p_bits[lane] = tx_bit;
          n_bits[lane] = ~tx_bit;
        end
        rcCb.TX_P <= p_bits;
        rcCb.TX_N <= n_bits;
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
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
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
  // Task: drive_idle
  //-------------------------------------------------------
  task automatic drive_idle();
    bit [9:0] encoded [0:PCIE_MAX_LANES-1];

    for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
      encoded[l] = encode_8b10b_symbol(IDLE_SYMBOL, 1'b0, lane_disparity[l]);
      lane_disparity[l] = next_running_disparity(encoded[l], lane_disparity[l]);
    end

    for (int b = 0; b < 10; b++) begin
      logic [PCIE_MAX_LANES-1:0] tx_p_bits, tx_n_bits;
      @(rcCb);
      tx_p_bits = '0;
      tx_n_bits = '0;
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
        if (encoded[l][b]) begin
          tx_p_bits[l] = 1'b1;
          tx_n_bits[l] = 1'b0;
        end
        else begin
          tx_p_bits[l] = 1'b0;
          tx_n_bits[l] = 1'b1;
        end
      end
      rcCb.TX_P <= tx_p_bits;
      rcCb.TX_N <= tx_n_bits;
    end
  endtask : drive_idle

  //-------------------------------------------------------
  // Task: receive_idle    [NEW - needed by run_configuration_idle below]
  //-------------------------------------------------------
  task automatic receive_idle(output bit [7:0] rx_byte [0:PCIE_MAX_LANES-1],
                               output bit       rx_ok   [0:PCIE_MAX_LANES-1]);
    bit [9:0] rx_encoded [0:PCIE_MAX_LANES-1];
    bit       all_ok;

    //If the watchdog (below) forced a re-lock, search for IDLE_SYMBOL's own
    //pattern - a COM search (like receive_ts uses) can never succeed here,
    //since no COM is ever sent during this phase.
    if (!symbol_lock_acquired) begin
      bit [9:0] locked_code [0:PCIE_MAX_LANES-1];
      bit       lock_found;
      acquire_idle_symbol_lock(locked_code, lock_found);
      if (!lock_found) begin
        foreach (rx_ok[l]) rx_ok[l] = 1'b0;
        foreach (rx_byte[l]) rx_byte[l] = '0;
        return;
      end
      //locked_code IS this symbol's content - use it directly rather than re-sampling
      //(re-sampling would consume the NEXT symbol's bits instead).
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
        bit decoded_is_k;
        decode_8b10b_symbol(locked_code[l], rx_lane_disparity[l], rx_byte[l], decoded_is_k, rx_ok[l]);
        rx_lane_disparity[l] = next_running_disparity(locked_code[l], rx_lane_disparity[l]);
        if (!rx_ok[l] || decoded_is_k) rx_ok[l] = 1'b0;
      end
      consec_invalid_rx_count = 0; //fresh lock - don't immediately re-trip the watchdog
      return;
    end

    for (int b = 0; b < 10; b++) begin
      @(rcCb);
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
        rx_encoded[l][b] = rcCb.RX_P[l];
    end

    all_ok = 1'b1;
    for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
      bit decoded_is_k;
      decode_8b10b_symbol(rx_encoded[l], rx_lane_disparity[l], rx_byte[l], decoded_is_k, rx_ok[l]);
      rx_lane_disparity[l] = next_running_disparity(rx_encoded[l], rx_lane_disparity[l]);
      // must be a legal decode AND actually be an Idle symbol - a legal-but-wrong
      // byte (phase off by a fraction, still lands on some other valid D-code)
      // used to pass this check forever with no warning ever firing
      if (!rx_ok[l] || decoded_is_k || rx_byte[l] != IDLE_SYMBOL) all_ok = 1'b0;
    end

    // same re-lock watchdog as receive_ts() - used to be missing here, which is
    // what stuck RC in Configuration.Idle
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

  //-------------------------------------------------------
  // Function: check_electrical_idle_exit_any_lane
  //-------------------------------------------------------
  function automatic bit check_electrical_idle_exit_any_lane();
    return ELECTRICAL_IDLE_EXIT_ASSUMED;
  endfunction : check_electrical_idle_exit_any_lane

  //-------------------------------------------------------
  // Function: perform_receiver_detection_all_lanes
  //-------------------------------------------------------
  function automatic bit [PCIE_MAX_LANES-1:0] perform_receiver_detection_all_lanes();
    bit [PCIE_MAX_LANES-1:0] lane_mask;
    lane_mask = '0;
    if (!RX_DETECT_ASSUMED) return lane_mask;
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
      lane_mask[lane] = 1'b1;
    end
    `uvm_info(name, $sformatf("Receiver detected on %0d active lane(s). Mask = %0h",
                               rc_agent_cfg_h.active_lanes, lane_mask), UVM_HIGH)
    return lane_mask;
  endfunction : perform_receiver_detection_all_lanes

  //-------------------------------------------------------
  // Function: detect_lane_reversal
  //-------------------------------------------------------
  function automatic bit detect_lane_reversal(input bit [7:0] ep_lane [0:PCIE_MAX_LANES-1]);
    for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
      if (ep_lane[l] !== (rc_agent_cfg_h.active_lanes - 1 - l))
        return 1'b0;
    return 1'b1;
  endfunction : detect_lane_reversal

  //-------------------------------------------------------
  //    DETECT
  //-------------------------------------------------------
  task automatic run_detect_quiet();
    `uvm_info(name, "Entering Detect.Quiet", UVM_MEDIUM)

    current_state           = DETECT_ST;
    current_detect_substate = DETECT_QUIET;

    rcCb.TX_P <= '0;
    rcCb.TX_N <= '0;

    repeat (rc_agent_cfg_h.detect_timeout_cycles) begin
      @(rcCb);
      if (check_electrical_idle_exit_any_lane()) begin
        `uvm_info(name, "Electrical Idle Exit detected - moving to Detect.Active", UVM_HIGH)
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_ACTIVE;
        return;
      end
    end

    `uvm_info(name, "Detect.Quiet timeout expired - moving to Detect.Active", UVM_HIGH)
    next_state           = DETECT_ST;
    next_detect_substate = DETECT_ACTIVE;
  endtask : run_detect_quiet

  task automatic run_detect_active();
    bit [PCIE_MAX_LANES-1:0] pass1_mask;
    bit [PCIE_MAX_LANES-1:0] pass2_mask;
    bit [PCIE_MAX_LANES-1:0] expected_mask;

    `uvm_info(name, "Entering Detect.Active", UVM_MEDIUM)

    current_state           = DETECT_ST;
    current_detect_substate = DETECT_ACTIVE;

    expected_mask = '0;
    for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++)
      expected_mask[lane] = 1'b1;

    pass1_mask = perform_receiver_detection_all_lanes();

    if (pass1_mask == '0) begin
      `uvm_info(name, "No receiver detected - returning to Detect.Quiet", UVM_HIGH)
      next_state           = DETECT_ST;
      next_detect_substate = DETECT_QUIET;
      return;
    end

    if (pass1_mask == expected_mask) begin
      `uvm_info(name, "Receiver detected on all active lanes - moving to Polling", UVM_HIGH)
      next_state             = POLLING_ST;
      next_polling_substate  = POLLING_ACTIVE;
      return;
    end

    `uvm_info(name, "Partial receiver detection - retrying Receiver Detection", UVM_HIGH)
    repeat (rc_agent_cfg_h.detect_timeout_cycles) @(rcCb);

    pass2_mask = perform_receiver_detection_all_lanes();

    if (pass2_mask == expected_mask) begin
      `uvm_info(name, "Receiver detected on retry - moving to Polling", UVM_HIGH)
      next_state             = POLLING_ST;
      next_polling_substate  = POLLING_ACTIVE;
    end
    else begin
      `uvm_info(name, "Receiver detection failed - returning to Detect.Quiet", UVM_HIGH)
      next_state           = DETECT_ST;
      next_detect_substate = DETECT_QUIET;
    end
  endtask : run_detect_active

  //-------------------------------------------------------
  //    CONFIGURATION.LINKWIDTH
  //-------------------------------------------------------
  task automatic run_linkwidth_start();
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_link_match_cnt;
    int unsigned            ts_attempt_cnt;

    `uvm_info(name, "Entering Configuration.Linkwidth.Start", UVM_MEDIUM)

    current_state           = CONFIG_ST;
    current_config_substate = CFG_LINKWIDTH_START;

    consec_link_match_cnt  = 0;
    ts_attempt_cnt          = 0;
    configured_link_number  = rc_agent_cfg_h.link_number;

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                        1'b0, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                        rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                        rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b0);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;
      ts1_rx_count++;

      if (rx_valid && rx_bytes.sym6_15_identifier[0] == TS1_ID_BYTE &&
          rx_bytes.sym1_link_number == configured_link_number &&
          rx_lane_number[0] == PAD_SYMBOL) begin
        consec_link_match_cnt++;
      end
      else begin
        consec_link_match_cnt = 0;
      end

      if (consec_link_match_cnt >= CONSEC_TS_REQUIRED) begin
        bit barrier_ok;
        `uvm_info(name, $sformatf("Configuration.Linkwidth.Start: %0d consecutive REAL matches confirmed - last RX: link=0x%0h lane=0x%0h id=0x%0h (expected link=0x%0h lane=PAD id=TS1_ID_BYTE)",
                                   consec_link_match_cnt, rx_bytes.sym1_link_number, rx_lane_number[0],
                                   rx_bytes.sym6_15_identifier[0], configured_link_number), UVM_LOW)
        `uvm_info(name, "Configuration.Linkwidth.Start local condition met - waiting for EP", UVM_HIGH)
        rc_ready_linkwidth_start = 1'b1;
        wait_for_partner_ready(ep_ready_linkwidth_start, time'(TIMEOUT_LINKWIDTH_MS * 1ms), barrier_ok);
        //NOT cleared here anymore - see race condition note where these flags are declared.

        if (!barrier_ok) begin
          `uvm_error(name, "Configuration.Linkwidth.Start: EP never reached readiness - returning to Detect")
          disable fork;
          next_state           = DETECT_ST;
          next_detect_substate = DETECT_QUIET;
          return;
        end

        `uvm_info(name, "Configuration.Linkwidth.Start complete - advancing to Linkwidth.Accept", UVM_HIGH)
        disable fork;
        next_state             = CONFIG_ST;
        next_config_substate   = CFG_LINKWIDTH_ACCEPT;
        return;
      end

      if (ts_attempt_cnt >= rc_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_info(name, "Configuration.Linkwidth.Start timeout - returning to Detect", UVM_HIGH)
        disable fork;
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_QUIET;
        return;
      end
    end
  endtask : run_linkwidth_start

  task automatic run_linkwidth_accept();
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            ts_attempt_cnt;

    `uvm_info(name, "Entering Configuration.Linkwidth.Accept", UVM_MEDIUM)

    current_state           = CONFIG_ST;
    current_config_substate = CFG_LINKWIDTH_ACCEPT;
    ts_attempt_cnt = 0;

    for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
      configured_lane_number[l] = l[7:0];

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                        1'b0, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                        rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                        rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      bit valid_group;

      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;
      ts1_rx_count++;

      if (rx_valid) begin
        valid_group = 1'b1;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] == PAD_SYMBOL) valid_group = 1'b0;

        if (valid_group) begin
          bit barrier_ok;
          `uvm_info(name, $sformatf("Configuration.Linkwidth.Accept: REAL valid Lane group RX: lane0=0x%0h lane1=0x%0h lane2=0x%0h lane3=0x%0h (none PAD=0xf7)",
                                     rx_lane_number[0], rx_lane_number[1], rx_lane_number[2], rx_lane_number[3]), UVM_LOW)
          `uvm_info(name, "Configuration.Linkwidth.Accept local condition met - waiting for EP", UVM_HIGH)
          rc_ready_linkwidth_accept = 1'b1;
          wait_for_partner_ready(ep_ready_linkwidth_accept, time'(TIMEOUT_LINKWIDTH_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Linkwidth.Accept: EP never reached readiness - returning to Detect")
            disable fork;
            next_state           = DETECT_ST;
            next_detect_substate = DETECT_QUIET;
            return;
          end

          `uvm_info(name, "Valid Lane group echoed by EP - advancing to Lanenum.Wait", UVM_HIGH)
          disable fork;
          next_state             = CONFIG_ST;
          next_config_substate   = CFG_LANENUM_WAIT;
          return;
        end
      end

      if (ts_attempt_cnt >= rc_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_info(name, "Configuration.Linkwidth.Accept timeout - returning to Detect", UVM_HIGH)
        disable fork;
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_QUIET;
        return;
      end
    end
  endtask : run_linkwidth_accept

  //-------------------------------------------------------
  //    CONFIGURATION.LANENUM    [NEW]
  //-------------------------------------------------------
  task automatic run_configuration_lanenum_wait();
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_match_cnt;
    int unsigned            ts_attempt_cnt;
    bit                     valid_lane_group;

    `uvm_info(name, "Entering Configuration.Lanenum.Wait", UVM_MEDIUM)

    current_state           = CONFIG_ST;
    current_config_substate = CFG_LANENUM_WAIT;

    consec_match_cnt = 0;
    ts_attempt_cnt   = 0;

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                        1'b0, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                        rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                        rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;
      ts1_rx_count++;

      if (rx_valid) begin
        valid_lane_group = 1'b1;
        if (rx_bytes.sym1_link_number != configured_link_number) valid_lane_group = 1'b0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) valid_lane_group = 1'b0;

        consec_match_cnt = valid_lane_group ? consec_match_cnt + 1 : 0;

        if (consec_match_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, $sformatf("Configuration.Lanenum.Wait: %0d consecutive REAL matches - RX link=0x%0h lane0=0x%0h (expected link=0x%0h lane0=0x%0h)",
                                     consec_match_cnt, rx_bytes.sym1_link_number, rx_lane_number[0],
                                     configured_link_number, configured_lane_number[0]), UVM_LOW)
          `uvm_info(name, "Configuration.Lanenum.Wait local condition met - waiting for EP", UVM_HIGH)
          rc_ready_lanenum_wait = 1'b1;
          wait_for_partner_ready(ep_ready_lanenum_wait, time'(TIMEOUT_LANENUM_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Lanenum.Wait: EP never reached readiness - returning to Detect")
            disable fork;
            next_state           = DETECT_ST;
            next_detect_substate = DETECT_QUIET;
            return;
          end

          `uvm_info(name, "Configuration.Lanenum.Wait completed", UVM_HIGH)
          disable fork;
          next_state            = CONFIG_ST;
          next_config_substate  = CFG_LANENUM_ACCEPT;
          return;
        end
      end

      if (ts_attempt_cnt >= rc_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Configuration.Lanenum.Wait Timeout")
        disable fork;
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_QUIET;
        return;
      end
    end
  endtask : run_configuration_lanenum_wait

  task automatic run_configuration_lanenum_accept();
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_match_cnt;
    int unsigned            ts_attempt_cnt;
    bit                     valid_group;
    bit                     smaller_link_detected;
    bit                     any_non_pad;

    `uvm_info(name, "Entering Configuration.Lanenum.Accept", UVM_MEDIUM)

    current_state           = CONFIG_ST;
    current_config_substate = CFG_LANENUM_ACCEPT;

    consec_match_cnt      = 0;
    ts_attempt_cnt         = 0;
    smaller_link_detected = 1'b0;

    fork
      forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                        1'b0, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                        rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                        rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;
      ts1_rx_count++;

      if (rx_valid) begin
        valid_group = 1'b1;
        if (rx_bytes.sym1_link_number != configured_link_number) valid_group = 1'b0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) valid_group = 1'b0;

        smaller_link_detected = 1'b0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if ((configured_lane_number[l] != PAD_SYMBOL) && (rx_lane_number[l] == PAD_SYMBOL))
            smaller_link_detected = 1'b1;

        consec_match_cnt = valid_group ? consec_match_cnt + 1 : 0;

        if (consec_match_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, $sformatf("Configuration.Lanenum.Accept: %0d consecutive REAL matches - RX link=0x%0h lane0=0x%0h (expected link=0x%0h lane0=0x%0h)",
                                     consec_match_cnt, rx_bytes.sym1_link_number, rx_lane_number[0],
                                     configured_link_number, configured_lane_number[0]), UVM_LOW)
          `uvm_info(name, "Configuration.Lanenum.Accept local condition met - waiting for EP", UVM_HIGH)
          rc_ready_lanenum_accept = 1'b1;
          wait_for_partner_ready(ep_ready_lanenum_accept, time'(TIMEOUT_LANENUM_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Lanenum.Accept: EP never reached readiness - returning to Detect")
            disable fork;
            next_state           = DETECT_ST;
            next_detect_substate = DETECT_QUIET;
            return;
          end

          `uvm_info(name, "Lane Number negotiation accepted", UVM_HIGH)
          disable fork;
          next_state            = CONFIG_ST;
          next_config_substate  = CFG_COMPLETE;
          return;
        end

        if (smaller_link_detected) begin
          `uvm_info(name, "Reducing negotiated Link Width", UVM_HIGH)
          for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
            configured_lane_number[l] = rx_lane_number[l];
          disable fork;
          next_state            = CONFIG_ST;
          next_config_substate  = CFG_LANENUM_WAIT;
          return;
        end

        any_non_pad = 1'b0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != PAD_SYMBOL) any_non_pad = 1'b1;

        if (!any_non_pad) begin
          `uvm_warning(name, "All received Lane Numbers are PAD")
          disable fork;
          next_state           = DETECT_ST;
          next_detect_substate = DETECT_QUIET;
          return;
        end
      end

      if (ts_attempt_cnt >= rc_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Configuration.Lanenum.Accept Timeout")
        disable fork;
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_QUIET;
        return;
      end
    end
  endtask : run_configuration_lanenum_accept

  //-------------------------------------------------------
  //    CONFIGURATION.COMPLETE / IDLE    [NEW]
  //-------------------------------------------------------
  task automatic run_configuration_complete();
    ts_ordered_set_bytes_t rx_bytes;
    bit [7:0]               rx_lane_number [0:PCIE_MAX_LANES-1];
    bit                     rx_valid;
    int unsigned            consec_ts2_cnt;
    int unsigned            ts_attempt_cnt;
    bit                     valid_group;

    `uvm_info(name, "Entering Configuration.Complete", UVM_MEDIUM)

    current_state           = CONFIG_ST;
    current_config_substate = CFG_COMPLETE;

    consec_ts2_cnt = 0;
    ts_attempt_cnt = 0;

    fork
      forever drive_ts(OS_TS2, configured_link_number, PAD_SYMBOL,
                        1'b0, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                        rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                        rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
    join_none

    forever begin
      receive_ts(rx_bytes, rx_lane_number, rx_valid);
      ts_attempt_cnt++;
      ts2_rx_count++;

      if (rx_valid) begin
        valid_group = 1'b1;
        if (rx_bytes.sym1_link_number != configured_link_number) valid_group = 1'b0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) valid_group = 1'b0;
        if (rx_bytes.sym6_15_identifier[0] != TS2_ID_BYTE) valid_group = 1'b0;

        consec_ts2_cnt = valid_group ? consec_ts2_cnt + 1 : 0;

        if (consec_ts2_cnt >= CONSEC_TS_REQUIRED) begin
          bit barrier_ok;
          `uvm_info(name, $sformatf("Configuration.Complete: %0d consecutive REAL TS2 matches - RX link=0x%0h lane0=0x%0h id=0x%0h (expected id=TS2_ID_BYTE=0x45)",
                                     consec_ts2_cnt, rx_bytes.sym1_link_number, rx_lane_number[0],
                                     rx_bytes.sym6_15_identifier[0]), UVM_LOW)
          `uvm_info(name, "Configuration.Complete local condition met - waiting for EP", UVM_HIGH)
          rc_ready_complete = 1'b1;
          wait_for_partner_ready(ep_ready_complete, time'(TIMEOUT_COMPLETE_MS * 1ms), barrier_ok);
          //NOT cleared here anymore - see race condition note where these flags are declared.

          if (!barrier_ok) begin
            `uvm_error(name, "Configuration.Complete: EP never reached readiness - returning to Detect")
            disable fork;
            next_state           = DETECT_ST;
            next_detect_substate = DETECT_QUIET;
            return;
          end

          `uvm_info(name, "Configuration.Complete Finished", UVM_HIGH)
          disable fork;
          next_state            = CONFIG_ST;
          next_config_substate  = CFG_IDLE;
          return;
        end
      end

      if (ts_attempt_cnt >= rc_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Configuration.Complete Timeout")
        disable fork;
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_QUIET;
        return;
      end
    end
  endtask : run_configuration_complete

  task automatic run_configuration_idle();
    bit [7:0]    rx_byte [0:PCIE_MAX_LANES-1];
    bit          rx_ok   [0:PCIE_MAX_LANES-1];
    bit          all_lanes_idle;
    int unsigned idle_attempt_cnt;
    time         start_time;

    `uvm_info(name, "Entering Configuration.Idle", UVM_MEDIUM)

    current_state           = CONFIG_ST;
    current_config_substate = CFG_IDLE;

    idle_rx_count     = 0;
    idle_tx_count     = 0;
    idle_attempt_cnt  = 0;
    start_time        = $time;

    fork
      forever begin
        drive_idle();
        idle_tx_count++;
      end
    join_none

    forever begin
      receive_idle(rx_byte, rx_ok);
      idle_attempt_cnt++;

      all_lanes_idle = 1'b1;
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
        if (!(rx_ok[l] && (rx_byte[l] == IDLE_SYMBOL))) all_lanes_idle = 1'b0;

      idle_rx_count = all_lanes_idle ? idle_rx_count + 1 : 0;

      if ((idle_rx_count >= MIN_IDLE_RX) && (idle_tx_count >= MIN_IDLE_TX)) begin
        bit barrier_ok;
        `uvm_info(name, $sformatf("Configuration.Idle: %0d consecutive REAL Idle symbols confirmed (tx=%0d)",
                                   idle_rx_count, idle_tx_count), UVM_LOW)
        `uvm_info(name, "Configuration.Idle local condition met - waiting for EP", UVM_HIGH)
        rc_ready_idle = 1'b1;
        wait_for_partner_ready(ep_ready_idle, time'(TIMEOUT_IDLE_MS * 1ms), barrier_ok);
        //NOT cleared here anymore - see race condition note where these flags are declared.

        if (!barrier_ok) begin
          `uvm_error(name, "Configuration.Idle: EP never reached readiness - returning to Detect")
          disable fork;
          next_state            = DETECT_ST;
          next_detect_substate  = DETECT_QUIET;
          idle_tx_count = 0;
          idle_rx_count = 0;
          return;
        end

        `uvm_info(name, "Configuration.Idle completed - Link Up (L0)", UVM_LOW)
        disable fork;
        next_state    = L0_ST;
        idle_tx_count = 0;
        idle_rx_count = 0;
        return;
      end

      if (($time - start_time) >= (TIMEOUT_IDLE_MS * 1ms)) begin
        `uvm_error(name, "Configuration.Idle Timeout")
        disable fork;
        next_state            = DETECT_ST;
        next_detect_substate  = DETECT_QUIET;
        idle_tx_count = 0;
        idle_rx_count = 0;
        return;
      end
    end
  endtask : run_configuration_idle

  //-------------------------------------------------------
  //    POLLING ACTIVE   [FIXED - real RX loop added, timeout units fixed]
  //-------------------------------------------------------
  task automatic run_polling_active();
    int unsigned            consec_rx_match_cnt;
    time                    start_time;

    `uvm_info(name, "Entering Polling.Active", UVM_MEDIUM)

    current_state             = POLLING_ST;
    current_polling_substate  = POLLING_ACTIVE;

    ts1_tx_count         = 0;
    consec_rx_match_cnt  = 0;
    start_time           = $time;

    fork
      forever begin
        drive_ts(OS_TS1, PAD_SYMBOL, PAD_SYMBOL,
                  1'b1, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                  rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                  rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b0);
        ts1_tx_count++;
        `uvm_info(name, $sformatf("TX TS1 #%0d: link=0x%0h lane=0x%0h",
                                   ts1_tx_count, PAD_SYMBOL, PAD_SYMBOL), UVM_HIGH)
      end
    join_none

    forever begin
      ts_ordered_set_bytes_t rx_bytes_i;
      bit [7:0]               rx_lane_number_i [0:PCIE_MAX_LANES-1];
      bit                     rx_valid_i;

      receive_ts(rx_bytes_i, rx_lane_number_i, rx_valid_i);
      ts1_rx_count++;

      if (ts1_rx_count == 1 || (ts1_rx_count % 128) == 0) begin
        `uvm_info(name, $sformatf("RX TS1 #%0d: valid=%0d link=0x%0h lane=0x%0h n_fts=0x%0h data_rate=0x%0h train_ctrl=0x%0h id=0x%0h",
                                   ts1_rx_count, rx_valid_i, rx_bytes_i.sym1_link_number, rx_lane_number_i[0],
                                   rx_bytes_i.sym3_n_fts, rx_bytes_i.sym4_data_rate_id,
                                   rx_bytes_i.sym5_training_ctrl, rx_bytes_i.sym6_15_identifier[0]),
                  UVM_LOW)
      end
      else begin
        `uvm_info(name, $sformatf("RX TS1 #%0d: valid=%0d link=0x%0h lane=0x%0h n_fts=0x%0h data_rate=0x%0h train_ctrl=0x%0h id=0x%0h",
                                   ts1_rx_count, rx_valid_i, rx_bytes_i.sym1_link_number, rx_lane_number_i[0],
                                   rx_bytes_i.sym3_n_fts, rx_bytes_i.sym4_data_rate_id,
                                   rx_bytes_i.sym5_training_ctrl, rx_bytes_i.sym6_15_identifier[0]),
                  UVM_HIGH)
      end

      if (rx_valid_i && rx_bytes_i.sym6_15_identifier[0] == TS1_ID_BYTE) begin
        consec_rx_match_cnt++;
        `uvm_info(name, $sformatf("Received matching TS1 (%0d/%0d)",
                                   consec_rx_match_cnt, CONSEC_TS_COUNT), UVM_HIGH)
      end
      else begin
        consec_rx_match_cnt = 0;
      end

      //Success: enough TS1 sent AND enough matching TS1 received back
      if ((ts1_tx_count >= TS1_1024_COUNT) && (consec_rx_match_cnt >= CONSEC_TS_COUNT)) begin
        `uvm_info(name, "Polling.Active completed successfully", UVM_LOW)
        disable fork;
        next_state             = POLLING_ST;
        next_polling_substate  = POLLING_CONFIG;
        ts1_tx_count = 0;
        ts1_rx_count = 0;
        return;
      end

      //1024 TS1 sent with no valid response -> Polling.Compliance (spec-defined trigger,
      //a count condition, not a time-elapsed one)
      if (ts1_tx_count >= TS1_1024_COUNT) begin
        `uvm_info(name, "Polling.Active: 1024 TS1 sent with no valid response -> Polling.Compliance", UVM_LOW)
        disable fork;
        next_state             = POLLING_ST;
        next_polling_substate  = POLLING_COMPLIANCE;
        ts1_tx_count = 0;
        ts1_rx_count = 0;
        return;
      end

      //Generic safety-net timeout
      if (($time - start_time) >= (POLLING_TIMEOUT_MS * 1ms)) begin
        `uvm_error(name, "Polling.Active Timeout")
        disable fork;
        next_state            = DETECT_ST;
        next_detect_substate  = DETECT_QUIET;
        ts1_tx_count = 0;
        ts1_rx_count = 0;
        return;
      end
    end
  endtask : run_polling_active

  // ---- Polling.Compliance ----
  // no built-in exit condition - stays here until exit_compliance_req is set externally
  task automatic run_polling_compliance();
    int unsigned compliance_pattern_count;

    `uvm_info(name, "Entering Polling.Compliance", UVM_MEDIUM)

    current_state             = POLLING_ST;
    current_polling_substate  = POLLING_COMPLIANCE;
    compliance_pattern_count  = 0;

    forever begin
      // placeholder - real Compliance Pattern is a scrambled bit sequence, not
      // a TS; using TS1 shape here just for timing until this gets built out
      drive_ts(OS_TS1, PAD_SYMBOL, PAD_SYMBOL,
                1'b0, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b0);
      compliance_pattern_count++;

      if (exit_compliance_req) begin
        `uvm_info(name, "Polling.Compliance: exit requested", UVM_LOW)
        exit_compliance_req = 1'b0;
        next_state             = DETECT_ST;
        next_detect_substate   = DETECT_QUIET;
        return;
      end
    end
  endtask : run_polling_compliance

  //-------------------------------------------------------
  //    POLLING CONFIGURE   [FIXED - real RX loop added, timeout units fixed]
  //-------------------------------------------------------
  task automatic run_polling_configuration();
    time start_time;
    bit  first_ts2_received;
    bit  lane_match;
    int unsigned rx_attempt_i;

    `uvm_info(name, "Entering Polling.Configuration", UVM_MEDIUM)

    current_state             = POLLING_ST;
    current_polling_substate  = POLLING_CONFIG;

    ts2_tx_count_complete = 0;
    ts2_rx_count          = 0;
    first_ts2_received     = 1'b0;
    rx_attempt_i           = 0;
    start_time             = $time;

    fork
      forever begin
        drive_ts(OS_TS2, PAD_SYMBOL, PAD_SYMBOL,
                  1'b1, rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                  rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                  rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
        if (first_ts2_received) ts2_tx_count_complete++;
      end
    join_none

    forever begin
      ts_ordered_set_bytes_t rx_bytes_i;
      bit [7:0]               rx_lane_number_i [0:PCIE_MAX_LANES-1];
      bit                     rx_valid_i;

      receive_ts(rx_bytes_i, rx_lane_number_i, rx_valid_i);
      rx_attempt_i++;

      if (rx_attempt_i == 1 || (rx_attempt_i % 128) == 0) begin
        `uvm_info(name, $sformatf("RX TS2 #%0d: valid=%0d link=0x%0h lane=0x%0h id=0x%0h ts2_tx_count_complete=%0d",
                                   rx_attempt_i, rx_valid_i, rx_bytes_i.sym1_link_number,
                                   rx_lane_number_i[0], rx_bytes_i.sym6_15_identifier[0],
                                   ts2_tx_count_complete), UVM_LOW)
      end

      //Fixed: genuinely consecutive matching (resets to 0 on a miss) instead of a pure
      //cumulative-ever-received count, and now also checks Link/Lane match.
      lane_match = (rx_lane_number_i[0] == PAD_SYMBOL);

      if (rx_valid_i && rx_bytes_i.sym6_15_identifier[0] == TS2_ID_BYTE &&
          rx_bytes_i.sym1_link_number == PAD_SYMBOL && lane_match) begin
        if (!first_ts2_received) first_ts2_received = 1'b1;
        ts2_rx_count++;
        `uvm_info(name, $sformatf("Received matching TS2 (consecutive=%0d)", ts2_rx_count), UVM_HIGH)
      end
      else begin
        ts2_rx_count = 0;
      end

      if ((ts2_tx_count_complete >= MIN_TS2_TX_COMPLETE) && (ts2_rx_count >= CONSEC_TS2_COMPLETE)) begin
        bit barrier_ok;
        `uvm_info(name, "Polling.Configuration local condition met - waiting for EP", UVM_HIGH)
        rc_ready_polling_config = 1'b1;
        wait_for_partner_ready(ep_ready_polling_config, time'(2 * POLLING_TIMEOUT_MS * 1ms), barrier_ok);
        //NOT cleared here anymore - see race condition note where these flags are declared.

        if (!barrier_ok) begin
          `uvm_error(name, "Polling.Configuration: EP never reached readiness - returning to Detect")
          disable fork;
          next_state             = DETECT_ST;
          next_detect_substate   = DETECT_QUIET;
          ts2_tx_count_complete  = 0;
          ts2_rx_count           = 0;
          return;
        end

        `uvm_info(name, "Polling.Configuration completed successfully", UVM_LOW)
        disable fork;
        next_state            = CONFIG_ST;
        next_config_substate  = CFG_LINKWIDTH_START;
        ts2_tx_count_complete = 0;
        ts2_rx_count          = 0;
        return;
      end

      //Fixed: was CONFIG_TIMEOUT_MS (2ms) - genuinely too tight for this exchange.
      if (($time - start_time) >= (2 * POLLING_TIMEOUT_MS * 1ms)) begin
        `uvm_error(name, "Polling.Configuration Timeout")
        disable fork;
        next_state            = DETECT_ST;
        next_detect_substate  = DETECT_QUIET;
        ts2_tx_count_complete = 0;
        ts2_rx_count          = 0;
        return;
      end
    end
  endtask : run_polling_configuration

  // ---- L0: data phase ----

  //-------------------------------------------------------
  // Task: drive_symbol_stream
  //-------------------------------------------------------
  task automatic drive_symbol_stream(input bit [7:0] byte_stream [], input bit is_k_stream []);
    for (int s = 0; s < byte_stream.size(); s++) begin
      bit [9:0] encoded [0:PCIE_MAX_LANES-1];

      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
        encoded[l] = encode_8b10b_symbol(byte_stream[s], is_k_stream[s], lane_disparity[l]);
        lane_disparity[l] = next_running_disparity(encoded[l], lane_disparity[l]);
      end

      for (int b = 0; b < 10; b++) begin
        logic [PCIE_MAX_LANES-1:0] tx_p_bits, tx_n_bits;
        @(rcCb);
        tx_p_bits = '0;
        tx_n_bits = '0;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++) begin
          if (encoded[l][b]) begin
            tx_p_bits[l] = 1'b1;
            tx_n_bits[l] = 1'b0;
          end
          else begin
            tx_p_bits[l] = 1'b0;
            tx_n_bits[l] = 1'b1;
          end
        end
        rcCb.TX_P <= tx_p_bits;
        rcCb.TX_N <= tx_n_bits;
      end
    end
  endtask : drive_symbol_stream

  //-------------------------------------------------------
  // Task: drive_skp
  //-------------------------------------------------------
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

  //-------------------------------------------------------
  // Tasks: push_tlp / push_dllp / push_flit_payload
  //-------------------------------------------------------
  task automatic push_tlp(input byte_queue_t payload);
    tlp_tx_queue.push_back(payload);
  endtask : push_tlp

  task automatic push_dllp(input byte_queue_t payload);
    dllp_tx_queue.push_back(payload);
  endtask : push_dllp

  task automatic push_flit_payload(input flit_payload_t payload);
    flit_tx_queue.push_back(payload);
  endtask : push_flit_payload

  //-------------------------------------------------------
  // Task: drive_tlp
  //-------------------------------------------------------
  task automatic drive_tlp();
    byte_queue_t payload;
    bit [7:0]    stream [];
    bit          is_k   [];
    int          n;

    payload = tlp_tx_queue[0];
    void'(tlp_tx_queue.pop_front());
    n = payload.size();
    stream = new[n+2];
    is_k   = new[n+2];

    stream[0] = STP_TOKEN; is_k[0] = 1'b1;
    for (int i = 0; i < n; i++) begin
      stream[1+i] = payload[i];
      is_k[1+i]   = 1'b0;
    end
    stream[n+1] = END_TOKEN; is_k[n+1] = 1'b1;

    drive_symbol_stream(stream, is_k);
  endtask : drive_tlp

  //-------------------------------------------------------
  // Task: drive_dllp
  //-------------------------------------------------------
  task automatic drive_dllp();
    byte_queue_t payload;
    bit [7:0]    stream [];
    bit          is_k   [];
    int          n;

    payload = dllp_tx_queue[0];
    void'(dllp_tx_queue.pop_front());
    n = payload.size();
    stream = new[n+2];
    is_k   = new[n+2];

    stream[0] = SDP_TOKEN; is_k[0] = 1'b1;
    for (int i = 0; i < n; i++) begin
      stream[1+i] = payload[i];
      is_k[1+i]   = 1'b0;
    end
    stream[n+1] = END_TOKEN; is_k[n+1] = 1'b1;

    drive_symbol_stream(stream, is_k);
  endtask : drive_dllp

  //-------------------------------------------------------
  // Task: drive_flit
  //-------------------------------------------------------
  task automatic drive_flit();
    flit_payload_t payload;
    flit_t         flit;
    bit [(FLIT_BYTES*8)-1:0] flit_bits;
    bit [7:0] stream [];
    bit       is_k   [];

    payload = flit_tx_queue[0];
    void'(flit_tx_queue.pop_front());

    stream = new[FLIT_BYTES];
    is_k   = new[FLIT_BYTES];

    flit.tlp_payload = '0;
    for (int i = 0; i < FLIT_TLP_PAYLOAD_BYTES; i++)
      flit.tlp_payload[(i*8) +: 8] = payload[i];
    flit.dlp = '0;
    flit.crc = '0;
    flit.fec = '0;

    flit_bits = flit;
    for (int i = 0; i < FLIT_BYTES; i++) begin
      stream[i] = flit_bits[((FLIT_BYTES-1-i)*8) +: 8];
      is_k[i]   = 1'b0;
    end

    drive_symbol_stream(stream, is_k);
  endtask : drive_flit

  //-------------------------------------------------------
  // Task: sample_one_symbol
  //-------------------------------------------------------
  task automatic sample_one_symbol(output bit [7:0] byte_val, output bit is_k, output bit valid);
    bit [9:0] code;
    for (int b = 0; b < 10; b++) begin
      @(rcCb);
      code[b] = rcCb.RX_P[0];
    end
    decode_8b10b_symbol(code, rx_lane_disparity[0], byte_val, is_k, valid);
    rx_lane_disparity[0] = next_running_disparity(code, rx_lane_disparity[0]);
  endtask : sample_one_symbol

  //-------------------------------------------------------
  // Task: run_l0
  //-------------------------------------------------------
  task automatic run_l0();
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

    current_state = L0_ST;

    current_rate                  = current_speed;
    directed_speed_change         = 1'b0;
    changed_speed_recovery        = 1'b0;
    successful_speed_negotiation  = 1'b0;

    transfer_mode = (current_speed >= FLIT_MODE_MANDATORY_FROM_GEN)
                    ? FLIT_MODE : rc_agent_cfg_h.preferred_transfer_mode;

    consec_rx_errors         = 0;
    skp_send_counter         = 0;
    last_legit_rx_time       = $realtime;
    ts_candidate_symbol_pos  = 0;
    ts_candidate_is_ts1      = 1'b0;
    consec_recovery_ts1_cnt  = 0;

    fork
      forever begin
        if (transfer_mode == FLIT_MODE) begin
          if (flit_tx_queue.size() > 0) drive_flit();
          else                          drive_idle();
        end
        else begin
          if (tlp_tx_queue.size() > 0) begin
            drive_tlp();
          end
          else if (dllp_tx_queue.size() > 0) begin
            drive_dllp();
          end
          else begin
            skp_send_counter++;
            if (skp_send_counter >= SKP_INTERVAL_SYMBOLS) begin
              drive_skp();
              skp_send_counter = 0;
            end
            else begin
              drive_idle();
            end
          end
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

      if (ts_candidate_symbol_pos == 0) begin
        if (rx_valid && rx_is_k && rx_byte == COM_SYMBOL) begin
          ts_candidate_symbol_pos = 1;
          ts_candidate_is_ts1     = 1'b1;
        end
      end
      else begin
        if (ts_candidate_symbol_pos == 4) begin
          if (!(rx_valid && rx_byte[7])) begin
            ts_candidate_is_ts1 = 1'b0;
          end
        end

        if (ts_candidate_symbol_pos >= 6 && ts_candidate_symbol_pos <= 15) begin
          if (!(rx_valid && !rx_is_k && rx_byte == TS1_ID_BYTE)) begin
            ts_candidate_is_ts1 = 1'b0;
          end
        end

        ts_candidate_symbol_pos++;

        if (ts_candidate_symbol_pos > 15) begin
          consec_recovery_ts1_cnt = ts_candidate_is_ts1 ? consec_recovery_ts1_cnt + 1 : 0;
          ts_candidate_symbol_pos = 0;

          if (consec_recovery_ts1_cnt >= CONSEC_TS_REQUIRED) begin
            `uvm_info(name, $sformatf("L0: %0d consecutive qualified TS1 windows observed - partner left L0, following into Recovery",
                                       consec_recovery_ts1_cnt), UVM_LOW)
            disable fork;
            next_state           = RECOVERY_ST;
            next_recovery_reason = RECOVERY_REASON_PARTNER_INITIATED;
            return;
          end
        end
      end

      if (recovery_request) begin
        `uvm_info(name, "L0: directed Recovery request", UVM_LOW)
        recovery_request = 1'b0;
        disable fork;
        next_state           = RECOVERY_ST;
        next_recovery_reason = RECOVERY_REASON_DIRECTED;
        return;
      end

      if (current_speed != pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed)) begin
        directed_speed_change = 1'b1;
        `uvm_info(name, $sformatf("L0: directed_speed_change asserted at %s - exiting L0 instantaneously, no handshake in L0 itself",
                                   current_speed.name()), UVM_LOW)
        disable fork;
        next_state           = RECOVERY_ST;
        next_recovery_reason = RECOVERY_REASON_SPEED_CHANGE;
        return;
      end

      if (consec_rx_errors >= MAX_CONSEC_RX_ERRORS) begin
        `uvm_warning(name, $sformatf("L0: %0d consecutive receive errors - entering Recovery",
                                      consec_rx_errors))
        disable fork;
        next_state           = RECOVERY_ST;
        next_recovery_reason = RECOVERY_REASON_ERROR_THRESHOLD;
        return;
      end

      if (($realtime - last_legit_rx_time) >= L0_IDLE_RX_TIMEOUT) begin
        `uvm_warning(name, "L0: no valid symbol received for too long - entering Recovery")
        disable fork;
        next_state           = RECOVERY_ST;
        next_recovery_reason = RECOVERY_REASON_IDLE_TIMEOUT;
        return;
      end
    end
  endtask : run_l0

  //-------------------------------------------------------
  //    RECOVERY   [NEW]
  //-------------------------------------------------------

  task automatic rcvrlock_timeout_exit(input bit saw_link_lane_match);
    next_recovery_substate = RECOVERY_RCVR_LOCK;
    if (changed_speed_recovery || (current_speed > GEN1)) begin
      next_state             = RECOVERY_ST;
      next_recovery_substate = RECOVERY_SPEED;
    end
    else if (saw_link_lane_match && !directed_speed_change) begin
      next_state            = CONFIG_ST;
      next_config_substate  = CFG_LINKWIDTH_START;
    end
    else begin
      next_state           = DETECT_ST;
      next_detect_substate = DETECT_QUIET;
    end
  endtask : rcvrlock_timeout_exit

  task automatic run_recovery_rcvr_lock();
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
    bit                     saw_link_lane_match;

    `uvm_info(name, $sformatf("Entering Recovery.RcvrLock at %s, speed_change=%0d",
                               current_speed.name(), directed_speed_change), UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_RCVR_LOCK;
    next_config_substate      = CFG_LINKWIDTH_START;

    consec_rx_match_cnt = 0;
    start_time          = $time;
    saw_link_lane_match = 1'b0;

    // Gen3+ uses 128b/130b TS Ordered Sets at Gen3+ - doesn't drop back to standard
    // format just because another speed step is starting
    if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
      // EIEOS establishes 130-bit block alignment before TS Ordered Sets.
      // Both link partners transmit EIEOSQ and acquire RX alignment together.
      fork
        drive_128b130b_eieosq();
        wait_for_128b130b_eieos_alignment(eieos_aligned);
      join
      if (!eieos_aligned) begin
        rcvrlock_timeout_exit(saw_link_lane_match);
        return;
      end
      initialize_128b130b_scramblers();
      start_time = $time;

      mod_tx_content.id           = MOD_TS1_ID;
      mod_tx_content.link_number  = configured_link_number;
      mod_tx_content.lane_number  = PAD_SYMBOL;
      mod_tx_content.n_fts         = rc_agent_cfg_h.ntfs;
      mod_tx_content.data_rate_id = {directed_speed_change, 7'h3E};
      mod_tx_content.ec_byte       = EC_DONE;
      mod_tx_content.payload       = 8'h01; //Gen6 capabilities placeholder

      tx_stop_requested = 1'b0;
      tx_stopped = 1'b0;
      fork
        drive_128b130b_ts_until_stop(mod_tx_content, tx_stop_requested, tx_stopped);
      join_none

      // The EIEOS detector returns on the sampled final bit, while the first
      // TS header is driven on the following clock edge. Drain the stale
      // pre-edge RX sample before receive_128b130b_ts consumes the header.
      @(rcCb);

      forever begin
        receive_128b130b_ts(mod_rx_content, mod_rx_valid);

        lane_match = (mod_rx_content.lane_number == configured_lane_number[0]);

        if (mod_rx_valid && mod_rx_content.link_number == configured_link_number && lane_match)
          saw_link_lane_match = 1'b1;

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
          `uvm_info(name, "Recovery.RcvrLock (128b/130b TS) complete - advancing to Recovery.RcvrCfg", UVM_HIGH)
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          next_state = RECOVERY_ST;
          if ((current_speed >= EQ_REQUIRED_MIN_GEN) && !equalization_done_this_speed) begin
            `uvm_info(name, "Recovery.RcvrLock complete - entering Downstream Equalization Phase 1", UVM_HIGH)
            next_recovery_substate = RECOVERY_EQ_PHASE1;
          end
          else begin
            next_recovery_substate = RECOVERY_RCVR_CFG;
          end
          return;
        end

        if (($time - start_time) >= (RECOVERY_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "Recovery.RcvrLock (128b/130b TS) 24 ms timeout - exit per spec")
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          rcvrlock_timeout_exit(saw_link_lane_match);
          return;
        end
      end
    end
    else begin
      fork
        forever drive_ts(OS_TS1, configured_link_number, PAD_SYMBOL,
                          directed_speed_change,
                          rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                          rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                          rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
      join_none

      forever begin
        receive_ts(rx_bytes, rx_lane_number, rx_valid);

        lane_match = 1'b1;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
          if (rx_lane_number[l] != configured_lane_number[l]) lane_match = 1'b0;

        if (rx_valid && rx_bytes.sym1_link_number == configured_link_number && lane_match)
          saw_link_lane_match = 1'b1;

        if (rx_valid &&
            (rx_bytes.sym6_15_identifier[0] == TS1_ID_BYTE || rx_bytes.sym6_15_identifier[0] == TS2_ID_BYTE) &&
            rx_bytes.sym4_data_rate_id[7] == directed_speed_change &&
            rx_bytes.sym1_link_number == configured_link_number &&
            lane_match) begin
          consec_rx_match_cnt++;
        end
        else begin
          consec_rx_match_cnt = 0;
        end

        if (consec_rx_match_cnt >= CONSEC_TS_COUNT) begin
          `uvm_info(name, "Recovery.RcvrLock complete - advancing to Recovery.RcvrCfg", UVM_HIGH)
          disable fork;
          next_state             = RECOVERY_ST;
          next_recovery_substate = RECOVERY_RCVR_CFG;
          return;
        end

        if (($time - start_time) >= (RECOVERY_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "Recovery.RcvrLock 24 ms timeout - exit per spec")
          disable fork;
          rcvrlock_timeout_exit(saw_link_lane_match);
          return;
        end
      end
    end
  endtask : run_recovery_rcvr_lock

  task automatic run_recovery_rcvr_cfg();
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

    `uvm_info(name, $sformatf("Entering Recovery.RcvrCfg at %s, speed_change=%0d",
                               current_speed.name(), directed_speed_change), UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_RCVR_CFG;

    consec_ts2_cnt = 0;
    start_time     = $time;

    if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
      mod_tx_content.id           = MOD_TS2_ID;
      mod_tx_content.link_number  = configured_link_number;
      mod_tx_content.lane_number  = PAD_SYMBOL;
      mod_tx_content.n_fts         = rc_agent_cfg_h.ntfs;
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
          // Continue transmitting TS2 so a partner that entered RcvrCfg later
          // can still collect its required consecutive TS2 set.
          repeat (16) drive_128b130b_ts(mod_tx_content);
          // Equalization is completed before RcvrCfg on Gen3+.
          need_another_speed_step = (current_speed != pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed));
          if (need_another_speed_step) begin
            `uvm_info(name, "Recovery.RcvrCfg (128b/130b TS) complete - another speed step needed, advancing to Recovery.Speed", UVM_HIGH)
            next_recovery_substate = RECOVERY_SPEED;
          end
          else begin
            `uvm_info(name, "Recovery.RcvrCfg (128b/130b TS) complete - advancing to Recovery.Idle", UVM_HIGH)
            next_recovery_substate = RECOVERY_IDLE;
          end
          next_state = RECOVERY_ST;
          return;
        end

        if (($time - start_time) >= (RCVRCFG_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "Recovery.RcvrCfg (128b/130b TS) 48 ms timeout - exit per spec")
          tx_stop_requested = 1'b1;
          wait (tx_stopped);
          if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
            next_state             = RECOVERY_ST;
            next_recovery_substate = RECOVERY_IDLE;
          end
          else begin
            next_state           = DETECT_ST;
            next_detect_substate = DETECT_QUIET;
          end
          return;
        end
      end
    end
    else begin
      fork
        forever drive_ts(OS_TS2, configured_link_number, PAD_SYMBOL,
                          directed_speed_change,
                          rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                          rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                          rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset, 1'b1);
      join_none

      forever begin
        receive_ts(rx_bytes, rx_lane_number, rx_valid);

        lane_match = 1'b1;
        for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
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
                     rc_agent_cfg_h.default_autonomous_change, rc_agent_cfg_h.default_elbc,
                     rc_agent_cfg_h.default_no_scrambling, rc_agent_cfg_h.default_loopback,
                     rc_agent_cfg_h.default_disable_link, rc_agent_cfg_h.default_hot_reset,
                     1'b1);

          need_another_speed_step = (current_speed != pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed));

          if (need_another_speed_step) begin
            `uvm_info(name, "Recovery.RcvrCfg complete - another speed step needed, advancing to Recovery.Speed", UVM_HIGH)
            next_state             = RECOVERY_ST;
            next_recovery_substate = RECOVERY_SPEED;
          end
          else begin
            `uvm_info(name, "Recovery.RcvrCfg complete - advancing to Recovery.Idle", UVM_HIGH)
            next_state             = RECOVERY_ST;
            next_recovery_substate = RECOVERY_IDLE;
          end
          return;
        end

        if (($time - start_time) >= (RCVRCFG_TIMEOUT_MS * 1ms)) begin
          `uvm_warning(name, "Recovery.RcvrCfg 48 ms timeout - exit per spec")
          disable fork;
          if (current_speed >= EQ_REQUIRED_MIN_GEN) begin
            next_state             = RECOVERY_ST;
            next_recovery_substate = RECOVERY_IDLE;
          end
          else begin
            next_state           = DETECT_ST;
            next_detect_substate = DETECT_QUIET;
          end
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
          for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
            encoded[lane] = encode_8b10b_symbol(
              (sym == 0) ? COM_SYMBOL : IDL_SYM,
              1'b1, lane_disparity[lane]);
            lane_disparity[lane] = next_running_disparity(encoded[lane], lane_disparity[lane]);
          end
          for (int b = 0; b < 10; b++) begin
            logic [PCIE_MAX_LANES-1:0] p_bits, n_bits;
            @(rcCb);
            p_bits = '0;
            n_bits = '0;
            for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
              p_bits[lane] = encoded[lane][b];
              n_bits[lane] = ~encoded[lane][b];
            end
            rcCb.TX_P <= p_bits;
            rcCb.TX_N <= n_bits;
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
    @(rcCb);

    // Assert the modeled Electrical Idle state after the complete EIOSQ.
    rcCb.TX_P <= '0;
    rcCb.TX_N <= '0;
    partner_idle_seen = 1'b0;
    idle_wait_start = $time;

    // The top-level directly cross-connects partner TX to local RX. Require
    // P=N=0 on every configured lane before permitting the logical rate change.
    do begin
      @( rcCb );
      all_lanes_idle = 1'b1;
      for (int lane = 0; lane < rc_agent_cfg_h.active_lanes; lane++) begin
        if ((rcCb.RX_P[lane] !== 1'b0) || (rcCb.RX_N[lane] !== 1'b0))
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

  //-------------------------------------------------------
  // Task: run_recovery_speed
  //-------------------------------------------------------
  task automatic run_recovery_speed();
    int unsigned seq_idx;
    bit found_idx;
    bit partner_idle_seen;
    pcie_gen_e requested_speed;

    `uvm_info(name, $sformatf("Entering Recovery.Speed (%s)", current_speed.name()), UVM_MEDIUM)
    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_SPEED;

    // Determine the requested next speed, but do not apply it until both ends
    // have entered Electrical Idle.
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
        (current_speed < pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed)))
      requested_speed = SPEED_UPGRADE_SEQUENCE[seq_idx+1];

    // Do not report success until partner Electrical Idle and the rate change complete.
    successful_speed_negotiation = 1'b0;
    drive_recovery_eiosq();
    enter_recovery_electrical_idle(partner_idle_seen);
    if (!partner_idle_seen) begin
      next_state = DETECT_ST;
      next_detect_substate = DETECT_QUIET;
      return;
    end

    changed_speed_recovery = (requested_speed != current_speed);
    current_speed = requested_speed;
    current_rate = current_speed;
    directed_speed_change = (current_speed < pcie_phy_effective_target(rc_agent_cfg_h.target_link_speed));
    if (changed_speed_recovery) equalization_done_this_speed = 1'b0;
    symbol_lock_acquired = 1'b0;
    successful_speed_negotiation = 1'b1;

    `uvm_info(name, $sformatf("Recovery.Speed: rate switched to %s; proceeding to Recovery.RcvrLock", current_speed.name()), UVM_LOW)
    next_state = RECOVERY_ST;
    next_recovery_substate = RECOVERY_RCVR_LOCK;
  endtask : run_recovery_speed

  // Phase 0 (EC=01b): RC sends a Tx preset, EP must echo it back before we move on
  task automatic run_recovery_eq_phase0();
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    `uvm_info(name, "Entering Recovery.Equalization Phase 0 (preset exchange)", UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_EQ_PHASE0;

    // fixed default preset (P3) - real selection is BER-driven, not modeled here
    negotiated_tx_preset = 8'h03; // Fixed preset 3 for the simplified EQ exchange

    consec_match_cnt = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS2_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = rc_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E; //SC=0 - speed change already completed by this point
    tx_content.ec_byte       = EC_PHASE0_1;
    tx_content.payload       = negotiated_tx_preset;

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    // Drop the pre-edge sample at the LTSSM substate boundary before parsing
    // the first block from the newly started equalization stream.
    @(rcCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE0_1 &&
          rx_content.payload == negotiated_tx_preset &&
          rx_content.link_number == configured_link_number) begin
        consec_match_cnt++;
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_REQUIRED) begin
        `uvm_info(name, "Equalization Phase 0 complete - preset echoed correctly - advancing to Phase 1", UVM_HIGH)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_EQ_PHASE1;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_RC, EQ_PHASE0, current_speed) * 1ms)) begin
        `uvm_warning(name, "Equalization Phase 0 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase0

  // Phase 1 (EC=01b, same as Phase 0): FS/LF calibration, both sides now on TS1
  task automatic run_recovery_eq_phase1();
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    int unsigned        rx_debug_count;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    `uvm_info(name, "Entering Recovery.Equalization Phase 1 (FS/LF exchange)", UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_EQ_PHASE1;

    consec_match_cnt = 0;
    rx_debug_count   = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = rc_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE0_1;
    tx_content.payload       = 8'h04; //FS/LF representative value - real full-swing/low-freq
                                       //capability computation not modeled here

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    @(rcCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      if (rx_debug_count < 4) begin
        `uvm_info(name, $sformatf("RC EQ1 RX DBG #%0d valid=%0b id=%02h ec=%02h link=%02h lane=%02h rate=%02h payload=%02h",
                                  rx_debug_count, rx_valid, rx_content.id, rx_content.ec_byte,
                                  rx_content.link_number, rx_content.lane_number,
                                  rx_content.data_rate_id, rx_content.payload), UVM_LOW)
        rx_debug_count++;
      end

      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE0_1 &&
          rx_content.link_number == configured_link_number) begin
        consec_match_cnt++;
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_COUNT) begin
        `uvm_info(name, "Equalization Phase 1 complete - advancing to Phase 2", UVM_HIGH)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_EQ_PHASE2;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_RC, EQ_PHASE1, current_speed) * 1ms)) begin
        `uvm_warning(name, "Equalization Phase 1 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase1

  // Phase 2 (EC=10b): RC adjusts EP's Tx coefficients - bounded rounds stand in
  // for a real BER-driven convergence loop
  task automatic run_recovery_eq_phase2();
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    `uvm_info(name, "Entering Recovery.Equalization Phase 2 (RC adjusts EP Tx)", UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_EQ_PHASE2;

    consec_match_cnt = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = rc_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE2;
    tx_content.payload       = 8'h09; //representative coefficient request (Inc/Dec/Inc) -
                                       //real per-iteration values driven by BER feedback,
                                       //not modeled here

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    @(rcCb);

    forever begin
      receive_128b130b_ts(rx_content, rx_valid);

      // accepts any coefficient status EP reports for Phase 2 - value itself
      // isn't checked since there's no real BER model to validate against
      if (rx_valid && rx_content.id == MOD_TS1_ID &&
          rx_content.ec_byte == EC_PHASE2 &&
          rx_content.link_number == configured_link_number) begin
        consec_match_cnt++;
      end
      else begin
        consec_match_cnt = 0;
      end

      if (consec_match_cnt >= CONSEC_TS_COUNT) begin
        `uvm_info(name, "Equalization Phase 2 complete (bounded round count reached) - advancing to Phase 3", UVM_HIGH)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_EQ_PHASE3;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_RC, EQ_PHASE2, current_speed) * 1ms)) begin
        `uvm_warning(name, "Equalization Phase 2 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase2

  // Phase 3 (EC=11b): roles flip, EP now adjusts RC's Tx coefficients
  task automatic run_recovery_eq_phase3();
    modified_ts_bytes_t tx_content;
    modified_ts_bytes_t rx_content;
    bit                 rx_valid;
    int unsigned        consec_match_cnt;
    time                start_time;
    bit                 tx_stop_requested;
    bit                 tx_stopped;

    `uvm_info(name, "Entering Recovery.Equalization Phase 3 (EP adjusts RC Tx)", UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_EQ_PHASE3;

    consec_match_cnt = 0;
    start_time       = $time;

    tx_content.id           = MOD_TS1_ID;
    tx_content.link_number  = configured_link_number;
    tx_content.lane_number  = PAD_SYMBOL;
    tx_content.n_fts         = rc_agent_cfg_h.ntfs;
    tx_content.data_rate_id = 8'h3E;
    tx_content.ec_byte       = EC_PHASE3;
    tx_content.payload       = 8'h07; //RC's own coefficient status, reported for EP to
                                       //evaluate - representative value, no real BER model

    tx_stop_requested = 1'b0;
    tx_stopped = 1'b0;
    fork
      drive_128b130b_ts_until_stop(tx_content, tx_stop_requested, tx_stopped);
    join_none

    @(rcCb);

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
        `uvm_info(name, "Equalization Phase 3 complete - EQUALIZATION COMPLETE - EC drops to 00b, advancing to Recovery.RcvrLock",
                  UVM_LOW)
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        equalization_done_this_speed = 1'b1;
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_RCVR_LOCK;
        return;
      end

      if (($time - start_time) >= (pcie_phy_recovery_eq_timeout_ms(PORT_RC, EQ_PHASE3, current_speed) * 1ms)) begin
        `uvm_warning(name, "Equalization Phase 3 timeout -> Recovery.Speed")
        tx_stop_requested = 1'b1;
        wait (tx_stopped);
        next_state             = RECOVERY_ST;
        next_recovery_substate = RECOVERY_SPEED;
        return;
      end
    end
  endtask : run_recovery_eq_phase3

  task automatic run_recovery_idle();
    bit [7:0]    rx_byte [0:PCIE_MAX_LANES-1];
    bit          rx_ok   [0:PCIE_MAX_LANES-1];
    bit          all_lanes_idle;
    int unsigned consec_idle_cnt;
    int unsigned idle_attempt_cnt;
    int unsigned local_idle_tx_count;

    `uvm_info(name, "Entering Recovery.Idle", UVM_MEDIUM)

    current_state             = RECOVERY_ST;
    current_recovery_substate = RECOVERY_IDLE;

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
      for (int l = 0; l < rc_agent_cfg_h.active_lanes; l++)
        if (!(rx_ok[l] && (rx_byte[l] == IDLE_SYMBOL))) all_lanes_idle = 1'b0;

      consec_idle_cnt = all_lanes_idle ? consec_idle_cnt + 1 : 0;

      if ((consec_idle_cnt >= MIN_IDLE_RX) && (local_idle_tx_count >= MIN_IDLE_TX)) begin
        `uvm_info(name, "Recovery.Idle completed - returning to L0", UVM_LOW)
        disable fork;
        next_state = L0_ST;
        return;
      end

      if (idle_attempt_cnt >= rc_agent_cfg_h.config_timeout_ts_count) begin
        `uvm_error(name, "Recovery.Idle Timeout - returning to Detect")
        disable fork;
        next_state           = DETECT_ST;
        next_detect_substate = DETECT_QUIET;
        return;
      end
    end
  endtask : run_recovery_idle

endinterface : pcie_phy_rc_driver_bfm

`endif
