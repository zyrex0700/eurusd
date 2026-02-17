# EURUSD M5 Multi-Strategy MT5 EA

This repository contains an Expert Advisor for MetaTrader 5:

- File: `EURUSD_M5_MultiStrategy_EA.mq5`
- Symbol/TF target: `EURUSD` on `M5`
- Strategies implemented:
  - Mean Reversion (Bollinger + RSI + ADX filter)
  - Trend Pullback (EMA20/50/200 + RSI)
  - Open-Range Breakout (session range)
  - Liquidity Sweep & Rejection
- Includes:
  - Risk-based position sizing
  - Daily loss cap and max trades/day
  - Session filters (liquid/quiet windows, UTC-based)
  - Manual news blackout list
  - Break-even, scale-out, ATR trailing, and time-stop

## Install
1. Open MT5 → `File` → `Open Data Folder`
2. Put `EURUSD_M5_MultiStrategy_EA.mq5` inside `MQL5/Experts/`
3. In MetaEditor, compile the file.
4. Attach EA to `EURUSD, M5` chart.

## Notes
- Keep `Algo Trading` enabled.
- Tune inputs in Strategy Tester with out-of-sample validation.
- For news filter, set `InpNewsTimesServerCSV` to semicolon-separated timestamps in server time.
