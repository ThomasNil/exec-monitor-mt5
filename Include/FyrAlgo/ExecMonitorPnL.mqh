//+------------------------------------------------------------------+
//|                                              ExecMonitorPnL.mqh |
//|  Per-EA (per magic number) PnL tracking for the Standard          |
//|  dashboard's "PnL" tab.                                           |
//|                                                                  |
//|  DELIBERATELY LOCAL-ONLY. This data lives in its own structure,  |
//|  architecturally separate from ExecMonitor.mqh's execution        |
//|  pipeline, and is NEVER touched by ExecMonitorUpload.mqh -- there |
//|  is no code path that sends it anywhere. PnL per strategy is more |
//|  sensitive than the anonymized execution metrics we do share, so  |
//|  it stays on the trader's machine, full stop.                    |
//|                                                                  |
//|  Scope: today (from local midnight) -- seeded once from history  |
//|  on init, then accumulated live from OnTradeTransaction. "Net"    |
//|  PnL is profit + swap + commission across the magic's deals.     |
//|                                                                  |
//|  EA integration:                                                 |
//|    OnInit             -> EM_PnL_Init()                           |
//|    OnTradeTransaction -> EM_PnL_OnTradeTransaction(trans)         |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"

//+------------------------------------------------------------------+
//| One strategy's running PnL, keyed by magic number.               |
//+------------------------------------------------------------------+
struct EMPnLEntry
  {
   long              magic;
   string            comment;        // last-seen deal comment, a hint at the EA's identity
   double            net_pnl;        // profit + swap + commission across this magic's deals
   int               closed_trades;  // count of closing deals (OUT / INOUT / OUT_BY)
   int               wins;           // closing deals with net > 0
  };

//--- module state
EMPnLEntry g_em_pnl[];
double     g_em_pnl_total     = 0.0;
int        g_em_pnl_total_out = 0;
int        g_em_pnl_total_win = 0;

//+------------------------------------------------------------------+
//| Internal: find the entry for a magic, creating it if absent.      |
//+------------------------------------------------------------------+
int EM_PnL_FindOrCreate(const long magic)
  {
   int n = ArraySize(g_em_pnl);
   for(int i = 0; i < n; i++)
      if(g_em_pnl[i].magic == magic) return i;

   ArrayResize(g_em_pnl, n + 1);
   g_em_pnl[n].magic         = magic;
   g_em_pnl[n].comment       = "";
   g_em_pnl[n].net_pnl       = 0.0;
   g_em_pnl[n].closed_trades = 0;
   g_em_pnl[n].wins          = 0;
   return n;
  }

//+------------------------------------------------------------------+
//| Internal: fold one deal into the per-magic totals.                |
//+------------------------------------------------------------------+
void EM_PnL_ProcessDeal(const ulong deal_ticket)
  {
   if(!HistoryDealSelect(deal_ticket)) return;

   ENUM_DEAL_TYPE dtype = (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal_ticket, DEAL_TYPE);
   if(dtype != DEAL_TYPE_BUY && dtype != DEAL_TYPE_SELL) return; // skip balance/credit ops

   long   magic   = HistoryDealGetInteger(deal_ticket, DEAL_MAGIC);
   string comment = HistoryDealGetString(deal_ticket, DEAL_COMMENT);
   double money   = HistoryDealGetDouble(deal_ticket, DEAL_PROFIT)
                  + HistoryDealGetDouble(deal_ticket, DEAL_SWAP)
                  + HistoryDealGetDouble(deal_ticket, DEAL_COMMISSION);
   ENUM_DEAL_ENTRY entry = (ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal_ticket, DEAL_ENTRY);

   int idx = EM_PnL_FindOrCreate(magic);
   g_em_pnl[idx].net_pnl += money;
   if(comment != "") g_em_pnl[idx].comment = comment;
   g_em_pnl_total += money;

   // A "closed trade" is counted on the exit deal. Partial closes count separately -- a
   // deal-level tally, not a position-level one, which is enough for a live PnL glance.
   if(entry == DEAL_ENTRY_OUT || entry == DEAL_ENTRY_INOUT || entry == DEAL_ENTRY_OUT_BY)
     {
      g_em_pnl[idx].closed_trades++;
      g_em_pnl_total_out++;
      if(money > 0.0)
        {
         g_em_pnl[idx].wins++;
         g_em_pnl_total_win++;
        }
     }
  }

//+------------------------------------------------------------------+
//| Internal: seed from today's deal history so the tab isn't empty   |
//| on attach. Same pre-collect-tickets pattern as the backfill:      |
//| HistoryDealSelect() inside the loop narrows the history cache, so  |
//| all tickets must be gathered before the per-deal processing.      |
//+------------------------------------------------------------------+
void EM_PnL_SeedToday()
  {
   datetime now = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(now, dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   datetime day_start = StructToTime(dt);

   if(!HistorySelect(day_start, now + 86400)) return;

   int total = HistoryDealsTotal();
   ulong tickets[];
   ArrayResize(tickets, total);
   int nt = 0;
   for(int i = 0; i < total; i++)
     {
      ulong t = HistoryDealGetTicket(i);
      if(t != 0) tickets[nt++] = t;
     }
   for(int i = 0; i < nt; i++)
      EM_PnL_ProcessDeal(tickets[i]);
  }

//+------------------------------------------------------------------+
//| Public: initialize. Call once from OnInit (after EM_Init).        |
//+------------------------------------------------------------------+
void EM_PnL_Init(const bool seed_today)
  {
   ArrayResize(g_em_pnl, 0);
   g_em_pnl_total     = 0.0;
   g_em_pnl_total_out = 0;
   g_em_pnl_total_win = 0;

   if(seed_today && !MQLInfoInteger(MQL_TESTER))
      EM_PnL_SeedToday();
  }

//+------------------------------------------------------------------+
//| Public: call from OnTradeTransaction. Accumulates live closes.    |
//+------------------------------------------------------------------+
void EM_PnL_OnTradeTransaction(const MqlTradeTransaction &trans)
  {
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
      EM_PnL_ProcessDeal(trans.deal);
  }

//+------------------------------------------------------------------+
//| Public: accessors for the dashboard.                              |
//+------------------------------------------------------------------+
int EM_PnL_Count()
  {
   return ArraySize(g_em_pnl);
  }

bool EM_PnL_GetEntry(const int i, EMPnLEntry &out)
  {
   if(i < 0 || i >= ArraySize(g_em_pnl)) return false;
   out = g_em_pnl[i];
   return true;
  }

void EM_PnL_GetTotals(double &total_pnl, int &closed_trades, int &wins)
  {
   total_pnl     = g_em_pnl_total;
   closed_trades = g_em_pnl_total_out;
   wins          = g_em_pnl_total_win;
  }
