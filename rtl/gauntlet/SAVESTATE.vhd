--	This program is free software; you can redistribute it and/or modify it under
--	the terms of the GNU General Public License version 3 or, at your option,
--	any later version as published by the Free Software Foundation.
--
--	This program is distributed in the hope that it will be useful,
--	but WITHOUT ANY WARRANTY; without even the implied warranty of
--	MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
--
-- For full details, see the GNU General Public License at www.gnu.org/licenses
--
-- Save state support for FPGA_GAUNTLET.
--
-- The save state bus works only while the game clocks are stopped. Registers
-- are read live over the bus. A value written over the bus goes into a
-- separate saved copy; while I_SS_LOAD is high, every register with a save
-- state port takes its saved copy on each of its clock edges, so a few game
-- clock cycles with I_SS_LOAD held restore all of them.

library ieee;
	use ieee.std_logic_1164.all;
	use ieee.numeric_std.all;

-- A group of registers on the save state bus, BYTES bytes from address BASE.
-- Byte n holds I_CUR(8n+7 downto 8n) and O_SAVED(8n+7 downto 8n).
-- Read data appears on O_SS_Q one I_SS_CLK edge after I_SS_A.
entity SS_REGS is
	generic (
		BASE  : natural;
		BYTES : natural
	);
	port (
		I_SS_CLK : in  std_logic;
		I_SS_A   : in  std_logic_vector(15 downto 0);
		I_SS_WE  : in  std_logic;
		I_SS_D   : in  std_logic_vector( 7 downto 0);
		O_SS_Q   : out std_logic_vector( 7 downto 0);

		I_CUR    : in  std_logic_vector(BYTES*8-1 downto 0);
		O_SAVED  : out std_logic_vector(BYTES*8-1 downto 0)
	);
end SS_REGS;

architecture RTL of SS_REGS is
	signal saved : std_logic_vector(BYTES*8-1 downto 0) := (others=>'0');
	signal q     : std_logic_vector( 7 downto 0) := (others=>'0');
begin
	O_SAVED <= saved;
	O_SS_Q  <= q;

	p_bus : process
	begin
		wait until rising_edge(I_SS_CLK);
		q <= (others=>'0');
		for i in 0 to BYTES-1 loop
			if unsigned(I_SS_A) = to_unsigned(BASE + i, 16) then
				q <= I_CUR(i*8+7 downto i*8);
				if I_SS_WE = '1' then
					saved(i*8+7 downto i*8) <= I_SS_D;
				end if;
			end if;
		end loop;
	end process;
end RTL;

library ieee;
	use ieee.std_logic_1164.all;
	use ieee.numeric_std.all;

-- 2**AW x 8 RAM with a save state port, as RAM_2K8.
entity SS_DPRAM is
	generic (
		AW : natural
	);
	port (
		I_CLK    : in  std_logic;
		I_EN     : in  std_logic;
		I_WR     : in  std_logic;
		I_ADDR   : in  std_logic_vector(AW-1 downto 0);
		I_DATA   : in  std_logic_vector( 7 downto 0);
		O_DATA   : out std_logic_vector( 7 downto 0);

		I_SS_CLK : in  std_logic;
		I_SS_EN  : in  std_logic;
		I_SS_WE  : in  std_logic;
		I_SS_A   : in  std_logic_vector(AW-1 downto 0);
		I_SS_D   : in  std_logic_vector( 7 downto 0);
		O_SS_Q   : out std_logic_vector( 7 downto 0)
	);
end SS_DPRAM;

architecture RTL of SS_DPRAM is
	type RAM_ARRAY is array (0 to 2**AW-1) of std_logic_vector(7 downto 0);
	shared variable RAM : RAM_ARRAY := (others=>(others=>'0'));
	signal ss_q   : std_logic_vector(7 downto 0) := (others=>'0');
	signal ss_sel : std_logic := '0';

	attribute ramstyle : string;
	attribute ramstyle of RAM : variable is "M10K";
begin
	p_RAM : process
	begin
		wait until rising_edge(I_CLK);
		if I_EN = '1' then
			if I_WR = '1' then
				RAM(to_integer(unsigned(I_ADDR))) := I_DATA;
			else
				O_DATA <= RAM(to_integer(unsigned(I_ADDR)));
			end if;
		end if;
	end process;

	p_RAM_SS : process
	begin
		wait until rising_edge(I_SS_CLK);
		ss_sel <= I_SS_EN;
		if I_SS_EN = '1' then
			if I_SS_WE = '1' then
				RAM(to_integer(unsigned(I_SS_A))) := I_SS_D;
			else
				ss_q <= RAM(to_integer(unsigned(I_SS_A)));
			end if;
		end if;
	end process;

	O_SS_Q <= ss_q when ss_sel = '1' else (others=>'0');
end RTL;

library ieee;
	use ieee.std_logic_1164.all;
	use ieee.numeric_std.all;

-- Saves and restores the 68010 registers with a handler that runs on the
-- 68010 itself, served from a window of otherwise unused ROM space:
--
--   0FF000-0FF0FF  handler code (HANDLER below)
--   0FF100-0FF17F  save area: D0-D7/A0-A6, SSP, USP, VBR, SFC, DFC (longs)
--   0FF180         poll word: 0 while I_PARK is high
--
-- Save: while I_PARK is high, the 68010 gets an interrupt on level 7, which
-- it cannot mask. Its vector fetch is answered with ENTRY. The handler writes
-- the registers to the save area and polls; O_PARKED rises at the first poll.
-- When I_PARK falls, the handler runs RESTORE and returns with RTE.
--
-- Load: I_CPU_RESET holds the 68010 in reset; it takes effect at once and
-- ends on a game clock edge. If I_RESUME is high, the reset vector fetch is
-- answered with RESTORE, so the 68010 restarts by loading the save area and
-- running RTE on the exception frame left on its stack by the save.
--
-- O_BUSY is high from the interrupt acknowledge or the held reset until the
-- 68010 fetches an instruction outside the window again, after its RTE.
--
-- The save area is on the save state bus at A000-A07F, high byte first.
entity SS_68K is
	port (
		I_MCKR      : in  std_logic;
		I_XCKR      : in  std_logic;

		I_ADDR      : in  std_logic_vector(23 downto 1);
		I_ASn       : in  std_logic;
		I_R_Wn      : in  std_logic;
		I_UDSn      : in  std_logic;
		I_LDSn      : in  std_logic;
		I_FC        : in  std_logic_vector( 2 downto 0);
		I_DATA      : in  std_logic_vector(15 downto 0);
		O_IPL7      : out std_logic;	-- raise the interrupt level to 7
		O_DI_EN     : out std_logic;	-- O_DI replaces the 68010 read data
		O_DI        : out std_logic_vector(15 downto 0);
		O_RUN       : out std_logic;	-- '0' holds the 68010 in reset

		-- asynchronous to the game clocks
		I_PARK      : in  std_logic;
		I_CPU_RESET : in  std_logic;
		I_RESUME    : in  std_logic;
		O_PARKED    : out std_logic;
		O_BUSY      : out std_logic;

		I_SS_CLK    : in  std_logic;
		I_SS_A      : in  std_logic_vector(15 downto 0);
		I_SS_WE     : in  std_logic;
		I_SS_D      : in  std_logic_vector( 7 downto 0);
		O_SS_Q      : out std_logic_vector( 7 downto 0)
	);
end SS_68K;

architecture RTL of SS_68K is
	type ROM_ARRAY is array (0 to 127) of std_logic_vector(15 downto 0);
	constant HANDLER : ROM_ARRAY := (
		-- ENTRY, 0FF000
		x"48F9", x"7FFF", x"000F", x"F100",	-- movem.l d0-d7/a0-a6,$0ff100
		x"23CF", x"000F", x"F13C",				-- move.l  a7,$0ff13c
		x"4E68",										-- move.l  usp,a0
		x"23C8", x"000F", x"F140",				-- move.l  a0,$0ff140
		x"4E7A", x"8801",							-- movec   vbr,a0
		x"23C8", x"000F", x"F144",				-- move.l  a0,$0ff144
		x"4E7A", x"8000",							-- movec   sfc,a0
		x"23C8", x"000F", x"F148",				-- move.l  a0,$0ff148
		x"4E7A", x"8001",							-- movec   dfc,a0
		x"23C8", x"000F", x"F14C",				-- move.l  a0,$0ff14c
		-- POLL, 0FF034
		x"4A79", x"000F", x"F180",				-- tst.w   $0ff180
		x"67F8",										-- beq.s   POLL
		-- RESTORE, 0FF03C
		x"2E79", x"000F", x"F13C",				-- movea.l $0ff13c,a7
		x"2079", x"000F", x"F14C",				-- movea.l $0ff14c,a0
		x"4E7B", x"8001",							-- movec   a0,dfc
		x"2079", x"000F", x"F148",				-- movea.l $0ff148,a0
		x"4E7B", x"8000",							-- movec   a0,sfc
		x"2079", x"000F", x"F144",				-- movea.l $0ff144,a0
		x"4E7B", x"8801",							-- movec   a0,vbr
		x"2079", x"000F", x"F140",				-- movea.l $0ff140,a0
		x"4E60",										-- move.l  a0,usp
		x"4CF9", x"7FFF", x"000F", x"F100",	-- movem.l $0ff100,d0-d7/a0-a6
		x"4E73",										-- rte
		others => x"4E71"							-- nop
	);
	constant ENTRY   : std_logic_vector(31 downto 0) := x"000FF000";
	constant RESTORE : std_logic_vector(31 downto 0) := x"000FF03C";

	signal
		sl_win,
		sl_code,
		sl_area,
		sl_ctrl,
		sl_rd,
		sl_cpusp,
		sl_prog,
		sl_hold,
		sl_irq_taken,
		sl_vec_pend,
		sl_boot_pend,
		sl_parked,
		sl_busy,
		sl_WRH,
		sl_WRL,
		sl_ss_hi,
		sl_ss_lo
								: std_logic := '0';
	-- the reset hold has an asynchronous set, so it powers up set (two cycles of
	-- reset at power-up, while the watchdog holds the 68010 in reset anyway)
	signal
		slv_rst				: std_logic_vector( 1 downto 0) := (others=>'1');
	signal
		slv_park_s,
		slv_resume_s
								: std_logic_vector( 1 downto 0) := (others=>'0');
	signal
		slv_area_hi,
		slv_area_lo,
		slv_ss_hi,
		slv_ss_lo
								: std_logic_vector( 7 downto 0) := (others=>'0');
	signal
		slv_vec,
		slv_boot,
		slv_ctrl
								: std_logic_vector(15 downto 0) := (others=>'0');
begin
	sl_win   <= '1' when I_ADDR(23 downto 9) = "000011111111000" else '0';
	sl_code  <= sl_win and not I_ADDR(8);
	sl_area  <= sl_win and I_ADDR(8) and not I_ADDR(7);
	sl_ctrl  <= sl_win and I_ADDR(8) and I_ADDR(7);
	sl_rd    <= (not I_ASn) and I_R_Wn;
	sl_cpusp <= I_FC(1) and I_FC(0);			-- interrupt acknowledge
	sl_prog  <= I_FC(1) and not I_FC(0);		-- program space

	-- reset: applied at once, released on the second I_MCKR edge
	p_rst : process(I_MCKR, I_CPU_RESET)
	begin
		if I_CPU_RESET = '1' then
			slv_rst <= "11";
		elsif rising_edge(I_MCKR) then
			slv_rst <= slv_rst(0) & '0';
		end if;
	end process;
	sl_hold <= slv_rst(1);
	O_RUN   <= not sl_hold;

	p_ctl : process
	begin
		wait until rising_edge(I_MCKR);
		slv_park_s   <= slv_park_s(0) & I_PARK;
		slv_resume_s <= slv_resume_s(0) & I_RESUME;

		if slv_park_s(1) = '1' then
			if sl_cpusp = '1' and I_ASn = '0' then
				sl_irq_taken <= '1';
				sl_vec_pend  <= '1';
				sl_busy      <= '1';
			end if;
			if sl_rd = '1' and sl_ctrl = '1' then
				sl_parked <= '1';
			end if;
		else
			sl_irq_taken <= '0';
			sl_parked    <= '0';
		end if;

		if sl_rd = '1' and sl_code = '1' and sl_hold = '0' then
			sl_vec_pend  <= '0';
			sl_boot_pend <= '0';
		end if;
		if sl_rd = '1' and sl_prog = '1' and sl_win = '0' and sl_vec_pend = '0' and sl_boot_pend = '0' and sl_hold = '0' then
			sl_busy <= '0';
		end if;

		if sl_hold = '1' then
			sl_vec_pend <= '0';
			if slv_resume_s(1) = '1' then
				sl_boot_pend <= '1';
				sl_busy      <= '1';
			else
				sl_boot_pend <= '0';
				sl_busy      <= '0';
			end if;
		end if;
	end process;

	O_IPL7   <= slv_park_s(1) and not sl_irq_taken and not sl_hold;
	O_PARKED <= sl_parked;
	O_BUSY   <= sl_busy;

	slv_ctrl <= x"0000" when slv_park_s(1) = '1' else x"0001";
	slv_vec  <= ENTRY(31 downto 16) when I_ADDR(1) = '0' else ENTRY(15 downto 0);
	-- reset vectors: SSP (set by RESTORE), then PC
	slv_boot <= x"0000" when I_ADDR(2) = '0' else
					RESTORE(31 downto 16) when I_ADDR(1) = '0' else RESTORE(15 downto 0);

	O_DI_EN <= '1' when sl_rd = '1' and sl_cpusp = '0' and
						(sl_win = '1' or sl_vec_pend = '1' or (sl_boot_pend = '1' and unsigned(I_ADDR(23 downto 3)) = 0)) else '0';
	O_DI <=
		HANDLER(to_integer(unsigned(I_ADDR(7 downto 1)))) when sl_code = '1' else
		slv_area_hi & slv_area_lo                          when sl_area = '1' else
		slv_ctrl                                           when sl_ctrl = '1' else
		slv_vec                                            when sl_vec_pend = '1' else
		slv_boot;

	-- save area, 32 x 16 bits used of 64 x 16
	sl_WRH   <= sl_area and not (I_UDSn or I_R_Wn);
	sl_WRL   <= sl_area and not (I_LDSn or I_R_Wn);
	sl_ss_hi <= '1' when I_SS_A(15 downto 7) = "101000000" and I_SS_A(0) = '0' else '0';
	sl_ss_lo <= '1' when I_SS_A(15 downto 7) = "101000000" and I_SS_A(0) = '1' else '0';

	u_area_hi : entity work.SS_DPRAM generic map (AW => 6) port map (
		I_CLK => I_XCKR, I_EN => sl_area, I_WR => sl_WRH, I_ADDR => I_ADDR(6 downto 1), I_DATA => I_DATA(15 downto 8), O_DATA => slv_area_hi,
		I_SS_CLK => I_SS_CLK, I_SS_EN => sl_ss_hi, I_SS_WE => I_SS_WE, I_SS_A => I_SS_A(6 downto 1), I_SS_D => I_SS_D, O_SS_Q => slv_ss_hi );
	u_area_lo : entity work.SS_DPRAM generic map (AW => 6) port map (
		I_CLK => I_XCKR, I_EN => sl_area, I_WR => sl_WRL, I_ADDR => I_ADDR(6 downto 1), I_DATA => I_DATA( 7 downto 0), O_DATA => slv_area_lo,
		I_SS_CLK => I_SS_CLK, I_SS_EN => sl_ss_lo, I_SS_WE => I_SS_WE, I_SS_A => I_SS_A(6 downto 1), I_SS_D => I_SS_D, O_SS_Q => slv_ss_lo );

	O_SS_Q <= slv_ss_hi or slv_ss_lo;
end RTL;
