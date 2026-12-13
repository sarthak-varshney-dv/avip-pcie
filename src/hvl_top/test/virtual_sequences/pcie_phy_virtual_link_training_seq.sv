`ifndef PCIE_PHY_VIRTUAL_LINK_TRAINING_SEQ_INCLUDED_
`define PCIE_PHY_VIRTUAL_LINK_TRAINING_SEQ_INCLUDED_


class pcie_phy_virtual_link_training_seq extends pcie_phy_virtual_base_seq;
  `uvm_object_utils(pcie_phy_virtual_link_training_seq)

  extern function new(string name = "pcie_phy_virtual_link_training_seq");
  extern virtual task body();
  extern virtual task run_rc_recovery_flow(input ltssm_state_e start_state, input recovery_substate_e start_substate, output bit reached_l0);
  extern virtual task run_ep_recovery_flow(input ltssm_state_e start_state, input recovery_substate_e start_substate, output bit reached_l0);

endclass : pcie_phy_virtual_link_training_seq

function pcie_phy_virtual_link_training_seq::new(string name = "pcie_phy_virtual_link_training_seq");
  super.new(name);
endfunction : new

task pcie_phy_virtual_link_training_seq::run_rc_recovery_flow(
    input ltssm_state_e start_state, input recovery_substate_e start_substate,
    output bit reached_l0);
  ltssm_state_e st;
  recovery_substate_e sub;
  int unsigned guard;
  reached_l0 = 1'b0;
  st = start_state;
  sub = start_substate;
  guard = 0;

  while ((st == RECOVERY_ST) && (guard < 32)) begin
    guard++;
    case (sub)
      RECOVERY_RCVR_LOCK: begin
        pcie_phy_rc_recovery_rcvrlock_seq q;
        q = pcie_phy_rc_recovery_rcvrlock_seq::type_id::create($sformatf("rc_lock_%0d", guard));
        q.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_RCVR_CFG: begin
        pcie_phy_rc_recovery_rcvrcfg_seq q;
        q = pcie_phy_rc_recovery_rcvrcfg_seq::type_id::create($sformatf("rc_cfg_%0d", guard));
        q.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_SPEED: begin
        pcie_phy_rc_recovery_speed_seq q;
        q = pcie_phy_rc_recovery_speed_seq::type_id::create($sformatf("rc_speed_%0d", guard));
        q.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_EQ_PHASE0, RECOVERY_EQ_PHASE1, RECOVERY_EQ_PHASE2, RECOVERY_EQ_PHASE3: begin
        pcie_phy_rc_recovery_equalization_seq q;
        q = pcie_phy_rc_recovery_equalization_seq::type_id::create($sformatf("rc_eq_%0d", guard));
        case (sub)
          RECOVERY_EQ_PHASE0: q.eq_phase = EQ_PHASE0;
          RECOVERY_EQ_PHASE1: q.eq_phase = EQ_PHASE1;
          RECOVERY_EQ_PHASE2: q.eq_phase = EQ_PHASE2;
          default:             q.eq_phase = EQ_PHASE3;
        endcase
        q.run_all = 1'b1;
        q.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_IDLE: begin
        pcie_phy_rc_recovery_idle_seq q;
        q = pcie_phy_rc_recovery_idle_seq::type_id::create("rc_recovery_idle");
        q.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
        st = q.req.rsp_state;
        if (st == L0_ST) reached_l0 = 1'b1;
        break;
      end
      default: begin
        `uvm_error(get_type_name(), $sformatf("RC Recovery flow reached unsupported substate %s", sub.name()))
        break;
      end
    endcase
    if (st != RECOVERY_ST) break;
  end
  if (guard >= 32)
    `uvm_error(get_type_name(), "RC Recovery flow exceeded 32 state transitions; stopping to prevent an infinite sequence loop")
endtask : run_rc_recovery_flow

task pcie_phy_virtual_link_training_seq::run_ep_recovery_flow(
    input ltssm_state_e start_state, input recovery_substate_e start_substate,
    output bit reached_l0);
  ltssm_state_e st;
  recovery_substate_e sub;
  int unsigned guard;
  reached_l0 = 1'b0;
  st = start_state;
  sub = start_substate;
  guard = 0;

  while ((st == RECOVERY_ST) && (guard < 32)) begin
    guard++;
    case (sub)
      RECOVERY_RCVR_LOCK: begin
        pcie_phy_ep_recovery_rcvrlock_seq q;
        q = pcie_phy_ep_recovery_rcvrlock_seq::type_id::create($sformatf("ep_lock_%0d", guard));
        q.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_RCVR_CFG: begin
        pcie_phy_ep_recovery_rcvrcfg_seq q;
        q = pcie_phy_ep_recovery_rcvrcfg_seq::type_id::create($sformatf("ep_cfg_%0d", guard));
        q.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_SPEED: begin
        pcie_phy_ep_recovery_speed_seq q;
        q = pcie_phy_ep_recovery_speed_seq::type_id::create($sformatf("ep_speed_%0d", guard));
        q.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_EQ_PHASE0, RECOVERY_EQ_PHASE1, RECOVERY_EQ_PHASE2, RECOVERY_EQ_PHASE3: begin
        pcie_phy_ep_recovery_equalization_seq q;
        q = pcie_phy_ep_recovery_equalization_seq::type_id::create($sformatf("ep_eq_%0d", guard));
        case (sub)
          RECOVERY_EQ_PHASE0: q.eq_phase = EQ_PHASE0;
          RECOVERY_EQ_PHASE1: q.eq_phase = EQ_PHASE1;
          RECOVERY_EQ_PHASE2: q.eq_phase = EQ_PHASE2;
          default:             q.eq_phase = EQ_PHASE3;
        endcase
        q.run_all = 1'b1;
        q.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
        st = q.req.rsp_state; sub = q.req.rsp_recovery_substate;
      end
      RECOVERY_IDLE: begin
        pcie_phy_ep_recovery_idle_seq q;
        q = pcie_phy_ep_recovery_idle_seq::type_id::create("ep_recovery_idle");
        q.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
        st = q.req.rsp_state;
        if (st == L0_ST) reached_l0 = 1'b1;
        break;
      end
      default: begin
        `uvm_error(get_type_name(), $sformatf("EP Recovery flow reached unsupported substate %s", sub.name()))
        break;
      end
    endcase
    if (st != RECOVERY_ST) break;
  end
  if (guard >= 32)
    `uvm_error(get_type_name(), "EP Recovery flow exceeded 32 state transitions; stopping to prevent an infinite sequence loop")
endtask : run_ep_recovery_flow

task pcie_phy_virtual_link_training_seq::body();
  pcie_phy_rc_detect_seq         rc_detect;
  pcie_phy_ep_detect_seq         ep_detect;
  pcie_phy_rc_polling_active_seq rc_poll_active;
  pcie_phy_ep_polling_active_seq ep_poll_active;

  `uvm_info(get_type_name(), $sformatf("Starting %s", get_type_name()), UVM_MEDIUM)

  //-------------------------------------------------------
  // Detect - both sides concurrently, each internally retries Quiet<->Active until it
  // genuinely reaches POLLING_ST or gives up.
  //-------------------------------------------------------
  rc_detect = pcie_phy_rc_detect_seq::type_id::create("rc_detect");
  ep_detect = pcie_phy_ep_detect_seq::type_id::create("ep_detect");
  fork
    rc_detect.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
    ep_detect.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
  join

  if (rc_detect.final_state != POLLING_ST || ep_detect.final_state != POLLING_ST) begin
    `uvm_error(get_type_name(), "Detect failed on at least one side - stopping training")
    return;
  end

  //-------------------------------------------------------
  // Polling.Active - both sides concurrently, same reasoning
  //-------------------------------------------------------
  rc_poll_active = pcie_phy_rc_polling_active_seq::type_id::create("rc_poll_active");
  ep_poll_active = pcie_phy_ep_polling_active_seq::type_id::create("ep_poll_active");
  fork
    rc_poll_active.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
    ep_poll_active.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
  join

  if (rc_poll_active.final_state == DETECT_ST || ep_poll_active.final_state == DETECT_ST) begin
    `uvm_error(get_type_name(), "Polling.Active timed out on at least one side - stopping training")
    return;
  end

  `uvm_info(get_type_name(),
            $sformatf("Reached Polling.%s on RC, Polling.%s on EP",
                      rc_poll_active.final_polling_substate.name(),
                      ep_poll_active.final_polling_substate.name()),
            UVM_LOW)

  //-------------------------------------------------------
  // Polling.Configuration - both sides concurrently
  //-------------------------------------------------------
  begin
    pcie_phy_rc_polling_configuration_seq rc_poll_cfg;
    pcie_phy_ep_polling_configuration_seq ep_poll_cfg;

    rc_poll_cfg = pcie_phy_rc_polling_configuration_seq::type_id::create("rc_poll_cfg");
    ep_poll_cfg = pcie_phy_ep_polling_configuration_seq::type_id::create("ep_poll_cfg");
    fork
      rc_poll_cfg.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
      ep_poll_cfg.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
    join

    if (rc_poll_cfg.final_state == DETECT_ST || ep_poll_cfg.final_state == DETECT_ST) begin
      `uvm_error(get_type_name(), "Polling.Configuration failed on at least one side - stopping training")
      return;
    end
  end

  //-------------------------------------------------------
  // Configuration.Linkwidth - both sides concurrently
  //-------------------------------------------------------
  begin
    pcie_phy_rc_config_linkwidth_seq rc_cfg_lw;
    pcie_phy_ep_config_linkwidth_seq ep_cfg_lw;

    rc_cfg_lw = pcie_phy_rc_config_linkwidth_seq::type_id::create("rc_cfg_lw");
    ep_cfg_lw = pcie_phy_ep_config_linkwidth_seq::type_id::create("ep_cfg_lw");
    fork
      rc_cfg_lw.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
      ep_cfg_lw.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
    join

    if (rc_cfg_lw.final_state == DETECT_ST || ep_cfg_lw.final_state == DETECT_ST) begin
      `uvm_error(get_type_name(), "Configuration.Linkwidth failed on at least one side - stopping training")
      return;
    end
  end

  //-------------------------------------------------------
  // Configuration.Lanenum - both sides concurrently
  //-------------------------------------------------------
  begin
    pcie_phy_rc_config_lanenum_seq rc_cfg_ln;
    pcie_phy_ep_config_lanenum_seq ep_cfg_ln;

    rc_cfg_ln = pcie_phy_rc_config_lanenum_seq::type_id::create("rc_cfg_ln");
    ep_cfg_ln = pcie_phy_ep_config_lanenum_seq::type_id::create("ep_cfg_ln");
    fork
      rc_cfg_ln.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
      ep_cfg_ln.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
    join

    if (rc_cfg_ln.final_state == DETECT_ST || ep_cfg_ln.final_state == DETECT_ST) begin
      `uvm_error(get_type_name(), "Configuration.Lanenum failed on at least one side - stopping training")
      return;
    end
  end

  //-------------------------------------------------------
  // Configuration.Complete + Idle - both sides concurrently, ends at L0_ST
  //-------------------------------------------------------
  begin
    pcie_phy_rc_config_complete_seq rc_cfg_complete;
    pcie_phy_ep_config_complete_seq ep_cfg_complete;

    rc_cfg_complete = pcie_phy_rc_config_complete_seq::type_id::create("rc_cfg_complete");
    ep_cfg_complete = pcie_phy_ep_config_complete_seq::type_id::create("ep_cfg_complete");
    fork
      rc_cfg_complete.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
      ep_cfg_complete.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
    join

    if (rc_cfg_complete.final_state != L0_ST || ep_cfg_complete.final_state != L0_ST) begin
      `uvm_error(get_type_name(), "Configuration.Complete/Idle failed on at least one side - stopping training")
      return;
    end
  end

  //-------------------------------------------------------
  // L0 - both sides concurrently. run_l0() runs indefinitely during healthy operation, so
  // both l0_seqs are started fire-and-forget (join_none) rather than waited on - reaching
  // this point with both sides confirming rsp_state=L0_ST IS the definition of successful
  // training completion for this sequence.
  //-------------------------------------------------------
  begin
    pcie_phy_rc_l0_seq rc_l0;
    pcie_phy_ep_l0_seq ep_l0;

    rc_l0 = pcie_phy_rc_l0_seq::type_id::create("rc_l0");
    ep_l0 = pcie_phy_ep_l0_seq::type_id::create("ep_l0");
    fork
      rc_l0.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
      ep_l0.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
    join

    if (rc_l0.final_state == L0_ST && ep_l0.final_state == L0_ST) begin
      `uvm_info(get_type_name(), "TRAINING COMPLETE - both RC and EP reached L0", UVM_LOW)
    end
    else begin
      `uvm_error(get_type_name(), "L0 entry failed on at least one side")
    end
  end

  //-------------------------------------------------------
  // Recovery orchestration. First acquire RcvrLock on both ports concurrently;
  // then independently follow each port's returned LTSSM state/substate. This
  // avoids assuming that both ports leave a stage at the same time or via the
  // same legal branch.
  //-------------------------------------------------------
  begin
    pcie_phy_rc_recovery_rcvrlock_seq rc_lock;
    pcie_phy_ep_recovery_rcvrlock_seq ep_lock;
    bit rc_lock_done;
    bit ep_lock_done;
    bit rc_reached_l0;
    bit ep_reached_l0;

    rc_lock = pcie_phy_rc_recovery_rcvrlock_seq::type_id::create("rc_initial_lock");
    ep_lock = pcie_phy_ep_recovery_rcvrlock_seq::type_id::create("ep_initial_lock");
    rc_lock_done = 1'b0;
    ep_lock_done = 1'b0;

    // Driver sequences can report L0 before the passive Endpoint monitor has
    // consumed the final Configuration.Complete/Idle symbols. Do not trigger
    // Recovery until both monitor proxies have observed L0 as well.
    begin
      time monitor_sync_start;
      monitor_sync_start = $time;
      while ((p_sequencer.pcie_phy_rc_mon_proxy_h.get_current_ltssm_state() != L0_ST) ||
             (p_sequencer.pcie_phy_ep_mon_proxy_h.get_current_ltssm_state() != L0_ST)) begin
        if (($time - monitor_sync_start) >= 100us) begin
          `uvm_error(get_type_name(), "Monitor proxies did not reach L0 within 100 us; Recovery was not requested")
          return;
        end
        #100ns;
      end
    end

    `uvm_info(get_type_name(), "Both monitor proxies reached L0; holding 5us before Recovery", UVM_LOW)
    #5us;

    // run_l0 may clear this shared request, so keep it asserted until both
    // initial RcvrLock sequence items have completed.
    fork
      begin
        while (!(rc_lock_done && ep_lock_done)) begin
          pcie_phy_pkg::recovery_request = 1'b1;
          #100ns;
        end
        pcie_phy_pkg::recovery_request = 1'b0;
      end
      begin
        rc_lock.start(p_sequencer.pcie_phy_rc_ltssm_seqr_h);
        rc_lock_done = 1'b1;
      end
      begin
        ep_lock.start(p_sequencer.pcie_phy_ep_ltssm_seqr_h);
        ep_lock_done = 1'b1;
      end
    join

    fork
      run_rc_recovery_flow(rc_lock.req.rsp_state, rc_lock.req.rsp_recovery_substate, rc_reached_l0);
      run_ep_recovery_flow(ep_lock.req.rsp_state, ep_lock.req.rsp_recovery_substate, ep_reached_l0);
    join

    if (rc_reached_l0 && ep_reached_l0)
      `uvm_info(get_type_name(), "RECOVERY COMPLETE - both RC and EP returned to L0", UVM_LOW)
    else
      `uvm_warning(get_type_name(), $sformatf("Recovery ended without both ports returning to L0 (RC=%0b, EP=%0b)", rc_reached_l0, ep_reached_l0))
  end

endtask : body

`endif
