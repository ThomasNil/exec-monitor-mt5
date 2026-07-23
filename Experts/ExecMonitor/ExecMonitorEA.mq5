//+------------------------------------------------------------------+
//|                                               ExecMonitorEA.mq5 |
//|  Thin shell around Include/FyrAlgo/ExecMonitor.mqh: attach to any |
//|  chart and it measures execution quality (slippage, execution    |
//|  time, spread at fill, ping) for every deal on the account --    |
//|  not just its own trades -- and shows a live dashboard.          |
//|                                                                  |
//|  Does not place, modify, or manage any trades.                   |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"
#property version   "1.0"
#property strict

#include <FyrAlgo\ExecMonitor.mqh>
#include <FyrAlgo\ExecMonitorUpload.mqh>   // before the panels: they read its sharing status
#include <FyrAlgo\ExecMonitorPnL.mqh>
#include <FyrAlgo\ExecMonitorPanel.mqh>
#include <FyrAlgo\ExecMonitorStandard.mqh>

enum ENUM_EM_DASHBOARD_MODE
  {
   EM_DASHBOARD_OFF      = 0,   // no on-chart panel (lightest -- for latency-sensitive setups)
   EM_DASHBOARD_LIGHT    = 1,   // lightweight text panel, minimal resource use
   EM_DASHBOARD_STANDARD = 2    // canvas panel: tabs (Execution / PnL), symbol/EA drill-down
  };

input group "=== Dashboard ==="
input ENUM_EM_DASHBOARD_MODE InpDashboardMode   = EM_DASHBOARD_STANDARD;
input int                    InpPanelX          = 10;
input int                    InpPanelY          = 20;
input color                  InpPanelTextColor  = clrWhite;         // Light mode only
input color                  InpPanelBgColor    = clrDarkSlateGray; // Light mode only
input bool                   InpPnlSeedToday    = true;             // seed the PnL tab from today's history on attach

input group "=== Symbol Tracking ==="
input int                    InpMaxActiveSymbols    = 10;    // symbols tracked at once (LRU-evicted beyond this)
input int                    InpTickBufferSize      = 600;   // ring buffer depth per symbol
input int                    InpPollIntervalMs      = 100;   // OnTimer / non-chart-symbol sampling rate
input int                    InpActiveSymbolIdleMin = 60;    // drop a symbol after this many idle minutes
input int                    InpTailLookbackMs      = 2000;  // pre-execution tick context window
input int                    InpTailMaxPoints       = 50;    // cap on stored tick-tail points per event

input group "=== Storage ==="
input bool                   InpPersistToSqlite = true;      // write to Common\Files\FyrAlgo\exec_monitor.sqlite

input group "=== History Backfill ==="
input bool                   InpBackfillHistory  = true;     // import past deals once on attach (slippage/exec time only, no spread/ping)
input datetime               InpBackfillFromDate = 0;        // start date; 0 = auto (5 years back from now)

input group "=== Backend Upload ==="
input bool                    InpUploadEnabled       = true;                        // upload queued rows to the backend
input string                  InpBackendUrl          = "https://api.fyralgo.com";   // must be whitelisted under Tools > Options > Expert Advisors
input int                     InpUploadBatchSize     = 50;                          // events per POST
input int                     InpUploadIntervalSec   = 45;                          // seconds between upload attempts

//+------------------------------------------------------------------+
//| Expert initialization                                             |
//+------------------------------------------------------------------+
int OnInit()
  {
   EventSetMillisecondTimer(InpPollIntervalMs);

   EM_Init(InpTickBufferSize, InpMaxActiveSymbols, InpActiveSymbolIdleMin,
           InpTailLookbackMs, InpTailMaxPoints, InpPersistToSqlite);

   // Per-EA PnL tracking (local-only, never uploaded) feeds the Standard panel's PnL tab.
   EM_PnL_Init(InpPnlSeedToday);

   if(InpDashboardMode == EM_DASHBOARD_STANDARD)
     {
      if(!EM_Std_Init(InpPanelX, InpPanelY))
         Print("ExecMonitorEA: Standard panel failed to initialize.");
      ChartSetInteger(0, CHART_EVENT_MOUSE_MOVE, false); // clicks only; no per-move event spam
     }

   // One-shot history import (slippage + execution time only). Runs on every attach while
   // enabled; it is idempotent (INSERT OR IGNORE), so re-scans import nothing already stored.
   if(InpBackfillHistory && !MQLInfoInteger(MQL_TESTER))
     {
      datetime backfill_from = (InpBackfillFromDate > 0)
                               ? InpBackfillFromDate
                               : TimeCurrent() - 5 * 365 * 24 * 60 * 60; // default: 5 years back
      EM_BackfillHistory(backfill_from);
     }

   if(InpUploadEnabled && !MQLInfoInteger(MQL_TESTER))
      EM_Upload_Init(InpBackendUrl, InpUploadBatchSize, InpUploadIntervalSec);

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   EventKillTimer();
   EM_Deinit();
   EM_PanelDestroy();
   EM_Std_Destroy();
  }

//+------------------------------------------------------------------+
//| Expert tick handler -- true-resolution sampling of _Symbol        |
//+------------------------------------------------------------------+
void OnTick()
  {
   EM_OnTick();
  }

//+------------------------------------------------------------------+
//| Timer handler -- polls other active symbols, refreshes panel      |
//+------------------------------------------------------------------+
void OnTimer()
  {
   EM_OnTimer();
   if(InpDashboardMode == EM_DASHBOARD_LIGHT)
      EM_PanelUpdate(InpPanelX, InpPanelY, InpPanelTextColor, InpPanelBgColor);
   else if(InpDashboardMode == EM_DASHBOARD_STANDARD)
      EM_Std_Update();
   if(InpUploadEnabled && !MQLInfoInteger(MQL_TESTER))
      EM_Upload_OnTimer();
  }

//+------------------------------------------------------------------+
//| Trade transaction handler -- catches every deal on the account,   |
//| not only ones this EA placed.                                     |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                         const MqlTradeRequest &request,
                         const MqlTradeResult &result)
  {
   EM_OnTradeTransaction(trans);
   EM_PnL_OnTradeTransaction(trans);
  }

//+------------------------------------------------------------------+
//| Chart event handler -- forwards clicks to the Standard panel.     |
//+------------------------------------------------------------------+
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
  {
   if(InpDashboardMode == EM_DASHBOARD_STANDARD && id == CHARTEVENT_CLICK)
      EM_Std_OnClick((int)lparam, (int)dparam);
  }
