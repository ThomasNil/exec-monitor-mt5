//+------------------------------------------------------------------+
//|                                             ExecMonitorPanel.mqh |
//|  Lightweight on-chart dashboard for ExecMonitor.mqh: a handful    |
//|  of OBJ_LABEL lines, cheap to redraw on every timer tick. This is |
//|  the "Light" panel; a nicer canvas-based "Standard" panel is not  |
//|  implemented yet (see ExecMonitorEA.mq5).                         |
//|                                                                  |
//|  #include ExecMonitor.mqh before this file.                      |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"

#define EM_PANEL_PREFIX "EM_Panel_"

//+------------------------------------------------------------------+
//| Internal: create or update one label line                        |
//+------------------------------------------------------------------+
void EM_PanelSetLine(const int line_index, const string text, const int x, const int y,
                      const color text_color)
  {
   string name = EM_PANEL_PREFIX + "Line" + IntegerToString(line_index);
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
      ObjectSetString(0, name, OBJPROP_FONT, "Consolas");
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 9);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
     }
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y + line_index * 15);
   ObjectSetInteger(0, name, OBJPROP_COLOR, text_color);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
  }

//+------------------------------------------------------------------+
//| Public: draw/refresh the Light dashboard. Call from OnTimer.      |
//+------------------------------------------------------------------+
void EM_PanelUpdate(const int x, const int y, const color text_color, const color bg_color)
  {
   EMAggregateStats stats;
   EM_GetAggregateStats(stats);

   int line_count = 7;
   string bg_name = EM_PANEL_PREFIX + "Background";
   if(ObjectFind(0, bg_name) < 0)
     {
      ObjectCreate(0, bg_name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, bg_name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, bg_name, OBJPROP_XSIZE, 260);
      ObjectSetInteger(0, bg_name, OBJPROP_BACK, false);
      ObjectSetInteger(0, bg_name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, bg_name, OBJPROP_HIDDEN, true);
     }
   ObjectSetInteger(0, bg_name, OBJPROP_XDISTANCE, x - 5);
   ObjectSetInteger(0, bg_name, OBJPROP_YDISTANCE, y - 5);
   ObjectSetInteger(0, bg_name, OBJPROP_YSIZE, line_count * 15 + 10);
   ObjectSetInteger(0, bg_name, OBJPROP_BGCOLOR, bg_color);
   ObjectSetInteger(0, bg_name, OBJPROP_COLOR, bg_color);

   double current_spread = 0.0;
   bool   has_spread = EM_GetCurrentSpread(_Symbol, current_spread);

   EMExecEvent last_ev;
   bool has_last = EM_GetLastEvent(last_ev);

   EM_PanelSetLine(0, "ExecMonitor -- live", x, y, text_color);
   EM_PanelSetLine(1, StringFormat("Trades (session): %d  (%d timed)", stats.trade_count, stats.timed_count),
                   x, y, text_color);
   EM_PanelSetLine(2, StringFormat("Avg exec time: %.0f ms", stats.avg_execution_ms), x, y, text_color);
   EM_PanelSetLine(3, StringFormat("Avg slippage: %.2f pts (%.2f)", stats.avg_slippage_points,
                                    stats.avg_slippage_money), x, y, text_color);
   EM_PanelSetLine(4, StringFormat("Avg spread @ fill: %.2f pts", stats.avg_spread_at_fill_points),
                   x, y, text_color);
   EM_PanelSetLine(5, StringFormat("Spread now (%s): %s", _Symbol,
                                    has_spread ? StringFormat("%.2f pts", current_spread) : "n/a"),
                   x, y, text_color);
   EM_PanelSetLine(6, StringFormat("Ping: %.0f ms  |  Last: %s",
                                    (double)TerminalInfoInteger(TERMINAL_PING_LAST) / 1000.0,
                                    has_last ? StringFormat("%s %s %.2fpts", last_ev.symbol, last_ev.deal_type,
                                                             last_ev.slippage_points) : "--"),
                   x, y, text_color);
  }

//+------------------------------------------------------------------+
//| Public: remove all panel objects. Call from OnDeinit.              |
//+------------------------------------------------------------------+
void EM_PanelDestroy()
  {
   ObjectsDeleteAll(0, EM_PANEL_PREFIX);
  }
