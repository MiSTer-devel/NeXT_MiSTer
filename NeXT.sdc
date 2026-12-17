derive_pll_clocks
derive_clock_uncertainty

# core specific constraints

# Pixel-clock domain (rtl/pll_vid.v, 100 MHz) -- asynchronous to all other domains.
set_clock_groups -asynchronous -group [get_clocks {emu|pllv|*|divclk}]
set_false_path -to [get_keepers {*_meta*}]

# Pipelined AP68040 on clk_cpu (56 MHz = 2 x clk_sys 28 MHz, same PLL, aligned edges).
# next_ap68040 runs its bus, transfer FSM, store buffer, and snoop presenter on
# clk_cpu under bclk_en (high only on clk_cpu cycles ending on a clk_sys edge),
# so all clk_cpu <-> clk_sys paths outside the bclk_en phase detector have a
# full clk_sys period (2 clk_cpu cycles).
set nxt_cpu_clk ""
set nxt_sys_clk ""
foreach_in_collection c [get_clocks {emu|pll|*divclk}] {
	set pc [get_clock_info -period $c]
	if {$pc eq ""} { continue }
	foreach_in_collection s [get_clocks {emu|pll|*divclk}] {
		set ps [get_clock_info -period $s]
		if {$ps eq ""} { continue }
		if {abs($ps - 2.0 * $pc) < 0.05} {
			set nxt_cpu_clk [get_clock_info -name $c]
			set nxt_sys_clk [get_clock_info -name $s]
		}
	}
}
if {$nxt_cpu_clk ne "" && $nxt_sys_clk ne ""} {
	post_message -type info "NeXT.sdc: clk_cpu = $nxt_cpu_clk, clk_sys = $nxt_sys_clk"
	set_multicycle_path -from [get_clocks $nxt_cpu_clk] -to [get_clocks $nxt_sys_clk] -setup -start 2
	set_multicycle_path -from [get_clocks $nxt_cpu_clk] -to [get_clocks $nxt_sys_clk] -hold  -start 1
	set_multicycle_path -from [get_clocks $nxt_sys_clk] -to [get_clocks $nxt_cpu_clk] -setup -end 2
	set_multicycle_path -from [get_clocks $nxt_sys_clk] -to [get_clocks $nxt_cpu_clk] -hold  -end 1
	set_multicycle_path -from [get_registers {*|cpu|g_bclk.ph_sys}] -to [get_clocks $nxt_cpu_clk] -setup -end 1
	set_multicycle_path -from [get_registers {*|cpu|g_bclk.ph_sys}] -to [get_clocks $nxt_cpu_clk] -hold  -end 0
} else {
	post_message -type critical_warning "NeXT.sdc: clk_cpu/clk_sys not found; CPU2X paths are not constrained as multicycle"
}

# LTC2308 interface: core uses SCK_DIV=2 (7 MHz), long CONVST (2 us),
# and two clk_sys cycles from CONVST falling to the first SDO capture.
# SCK is gated and its start phase moves with the fractional sample divider;
# a continuously running divide-by-four generated clock would be incorrect.
# Instead bound the root-clock-referenced Tco and Tsu explicitly. TimeQuest
# includes launch clock insertion in output Tco and subtracts capture clock
# insertion from input Tsu; these are NOT bounds on data routing alone.
# The two sides use the same clk_sys reference, so their clock insertion
# terms combine into the actual round-trip skew. Each 71.429 ns half-period
# allows 18 ns output Tco + 2 ns board + 15 ns ADC enable/data-valid +
# 2 ns board + 18 ns input Tsu = 55 ns, leaving >16 ns margin.
# SDI changes on SCK falling; it has the same half-period setup budget and
# a further half-period hold before its next change (ADC hold requirement 2.5 ns).
# CONVST remains high for 2 us: even 18 ns output skew leaves >1.6 us for
# conversion. The 2 ns one-way board allowance covers the on-board interface.
# tb/check_adc_timing.tcl checks all corners, both budgets, and their common
# clock reference. No input/output delay is added on top of these exceptions.
set_max_delay 18.000 -from [get_ports ADC_SDO]
set_min_delay 0.000 -from [get_ports ADC_SDO]
set_max_delay 18.000 -to [get_ports {ADC_SCK ADC_SDI ADC_CONVST}]
set_min_delay 0.000 -to [get_ports {ADC_SCK ADC_SDI ADC_CONVST}]
