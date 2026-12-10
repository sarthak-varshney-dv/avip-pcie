# PCIe PHY AVIP — Recovery update

## Modeled scope

This update targets the digital, non-FLIT Recovery path for PCIe Gen1–Gen5:

- Gen1–Gen2: 8b/10b TS/EIOS handling.
- Gen3–Gen5: 128b/130b Modified TS, EIEOS alignment, and deterministic EQ phases.
- Gen6 requests are capped to Gen5 in the Recovery target and advertised rate fields. Gen6 PAM4, FEC, and FLIT behavior are not modeled.
- The direct digital TX/RX lane abstraction is retained; no PIPE or analog PHY/PLL model is added.

## Recovery fixes in this update

- Gen3+ now enters Equalization from Recovery.RcvrLock: RC starts Phase 1 and EP starts Phase 0. After Phase 3, both sides return through RcvrLock and then proceed to RcvrCfg.
- RC/EP monitors follow the same RcvrLock → EQ and RcvrCfg → Speed/Idle transitions as their drivers.
- The EP Phase 0/Phase 1 receive checks are aligned with the RC Phase 1/Phase 2 transmit progression so the two independently progressing sides can complete EQ.
- Gen3+ RcvrCfg continues transmitting Modified TS2 after the initial matching set, matching the existing Gen1/Gen2 continuation behavior.
- A shared effective-target helper caps configured Gen6 requests to Gen5. The cap is applied consistently to advertisement, Recovery progression, and monitor expectations.
- Directed Speed Change remains asserted while the current speed is below the effective target and clears at the target.
- `successful_speed_negotiation` is cleared when a Recovery.Speed attempt starts and set only after partner Electrical Idle is observed and the modeled rate change completes.

## Validation status

The source edits were reviewed with static consistency checks and the archive was integrity-checked. No SystemVerilog simulator/compiler was available in the editing environment, so this update has **not** been compiled or simulated.

Recommended directed runs in the user's simulator:

1. Gen1 → Gen2 (8b/10b).
2. Gen2 → Gen3 (8b/10b to 128b/130b, including EQ Phase 0–3).
3. Gen3 → Gen4.
4. Gen4 → Gen5.
5. Request Gen6 and confirm the modeled final target is Gen5.

The current work does not add a full partner-capability intersection algorithm or a complete timeout-driven fallback policy. Those need separate coordinated behavior and directed failure tests; this update keeps the deterministic successful-path model intact.
