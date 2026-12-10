`ifndef PCIE_PHY_RC_RECOVERY_IDLE_SEQ_INCLUDED_
`define PCIE_PHY_RC_RECOVERY_IDLE_SEQ_INCLUDED_

// Recovery.Idle: transmit/receive IDLE symbols until both directions satisfy
// the driver's idle-count requirements. Successful exit is L0; timeout is Detect.Quiet.
class pcie_phy_rc_recovery_idle_seq extends uvm_sequence #(pcie_phy_rc_tx);
  `uvm_object_utils(pcie_phy_rc_recovery_idle_seq)
  pcie_phy_rc_tx req;

  function new(string name = "pcie_phy_rc_recovery_idle_seq");
    super.new(name);
  endfunction

  task body();
    req = pcie_phy_rc_tx::type_id::create("req");
    start_item(req);
    if (!req.randomize()) `uvm_error(get_type_name(), "Randomization failed")
    req.is_bfm_verify_item = 1'b0;
    req.task_id            = LTSSM_TASK_RECOVERY_IDLE;
    finish_item(req);

    case (req.rsp_state)
      L0_ST: `uvm_info(get_type_name(), "Recovery.Idle -> L0", UVM_LOW)
      DETECT_ST: begin
        `uvm_warning(get_type_name(), "Recovery.Idle timed out -> Detect")
        if (req.rsp_detect_substate != DETECT_QUIET)
          `uvm_error(get_type_name(), $sformatf("Detect must be entered at Detect.Quiet, got %s", req.rsp_detect_substate.name()))
      end
      default: `uvm_error(get_type_name(), $sformatf("Recovery.Idle: unexpected exit state %s", req.rsp_state.name()))
    endcase
  endtask
endclass : pcie_phy_rc_recovery_idle_seq

`endif
