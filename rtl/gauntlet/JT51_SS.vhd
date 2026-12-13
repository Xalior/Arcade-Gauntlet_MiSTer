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
-- The YM2151 (jt51) with save state support by register replay.
--
-- jt51 keeps its state in pipelines with no save state port, so this layer
-- keeps a shadow of every register value the CPU writes, and a load rebuilds
-- the chip from it: reset, then every register written again. The register
-- contents, the key on state of each channel and the selected register come
-- back exactly. Not restored: the operator phases and envelope levels, the
-- LFO phase, the noise generator and the timer counts. Each key held at the
-- save starts again from its attack.
--
-- Shadow, on I_MCKR:
--   RAM (save state bus BASE_RAM to BASE_RAM+FF): the last value written to
--   each register since the chip came out of reset, else the value that
--   gives the register its reset state (jt51 resets TL and RR to all ones);
--   index 08 (key on) is not used, and index 19 holds AMD only.
--   Registers (save state bus BASE_REG, 7 bytes): selected register, the key
--   on operators of each channel, PMD, and the shadow clear state.
-- A YM2151 reset clears the shadow. The clear writes one RAM entry per I_MCKR
-- cycle, and the chip is held in reset until it is done, so the chip and the
-- shadow both ignore writes until then.
--
-- Load: while I_SS_LOAD is high the game clocks run with the CPU bus held off.
-- The replay resets jt51 and writes the shadow back through the chip's CPU
-- port, running jt51 on every I_MCKR cycle meanwhile. O_SS_BUSY is high until
-- the replay is done, and the load must keep I_SS_LOAD high until then.

library ieee;
	use ieee.std_logic_1164.all;
	use ieee.numeric_std.all;

entity JT51_SS is
	generic (
		BASE_RAM : natural;
		BASE_REG : natural
	);
	port (
		I_MCKR    : in  std_logic;
		I_RST     : in  std_logic;	-- active high, from the sound board latch
		I_CEN     : in  std_logic;
		I_CEN_P1  : in  std_logic;
		I_CSn     : in  std_logic;
		I_WRn     : in  std_logic;
		I_A0      : in  std_logic;
		I_DIN     : in  std_logic_vector( 7 downto 0);
		O_DOUT    : out std_logic_vector( 7 downto 0);
		O_XLEFT   : out signed(15 downto 0);
		O_XRIGHT  : out signed(15 downto 0);

		I_SS_CLK  : in  std_logic;
		I_SS_A    : in  std_logic_vector(15 downto 0);
		I_SS_WE   : in  std_logic;
		I_SS_D    : in  std_logic_vector( 7 downto 0);
		O_SS_Q    : out std_logic_vector( 7 downto 0);
		I_SS_LOAD : in  std_logic;
		O_SS_BUSY : out std_logic
	);
end JT51_SS;

architecture RTL of JT51_SS is
	component jt51
	port (
		rst     : in  std_logic;
		clk     : in  std_logic;
		cen     : in  std_logic;
		cen_p1  : in  std_logic;
		cs_n    : in  std_logic;
		wr_n    : in  std_logic;
		a0      : in  std_logic;
		din     : in  std_logic_vector(7 downto 0);
		dout    : out std_logic_vector(7 downto 0);
		ct1     : out std_logic;
		ct2     : out std_logic;
		irq_n   : out std_logic;
		sample  : out std_logic;
		left    : out std_logic_vector(15 downto 0);
		right   : out std_logic_vector(15 downto 0);
		xleft   : out signed(15 downto 0);
		xright  : out signed(15 downto 0)
	);
	end component;

	type kon_array is array (0 to 7) of std_logic_vector(3 downto 0);

	-- shadow
	signal sel       : std_logic_vector(7 downto 0) := (others=>'0');
	signal kon       : kon_array := (others=>(others=>'0'));
	signal pmd       : std_logic_vector(6 downto 0) := (others=>'0');
	signal clr_run   : std_logic := '0';	-- clearing the RAM
	signal clr_idx   : unsigned(7 downto 0) := (others=>'0');
	signal cpu_wr    : std_logic;
	signal ram_cpu_we, ram_en, ram_wr : std_logic;
	signal ram_a     : std_logic_vector(7 downto 0);
	signal ram_d, ram_q : std_logic_vector(7 downto 0);

	-- replay
	type rp_state is (RP_IDLE, RP_RESET, RP_READ, RP_ADDR, RP_DATA, RP_WAIT, RP_LAST, RP_DONE);
	signal rp        : rp_state := RP_IDLE;
	signal rp_rst    : std_logic := '0';
	signal rp_wr     : std_logic := '0';
	signal rp_a0     : std_logic := '0';
	signal rp_din    : std_logic_vector(7 downto 0) := (others=>'0');
	signal rp_idx    : unsigned(8 downto 0) := (others=>'0');	-- 000-0FF RAM, 100 PMD, 101-108 key on, 109 selected register
	signal rp_cnt    : unsigned(5 downto 0) := (others=>'0');
	signal rp_val    : std_logic_vector(7 downto 0);

	-- jt51 ports
	signal ym_rst, ym_cen, ym_cen_p1, ym_cs_n, ym_wr_n, ym_a0 : std_logic;
	signal ym_din    : std_logic_vector(7 downto 0);

	-- save state bus
	signal ss_ram_en : std_logic;
	signal ss_q_ram, ss_q_reg : std_logic_vector(7 downto 0);
	signal ss_cur, ss_ld : std_logic_vector(55 downto 0);

	-- register writes jt51 takes: the data write sets its busy flag for 32
	-- cen_p1 cycles, and an operator or channel update waits for its slot in
	-- the 32 slot rotation, so the replay leaves 40 cycles after each one
	constant RP_GAP  : natural := 40;

	-- a write of this value gives register r its jt51 reset state
	function RESET_VAL(r : std_logic_vector(7 downto 0)) return std_logic_vector is
	begin
		if r(7 downto 5) = "011" then
			return x"7F";	-- TL
		elsif r(7 downto 5) = "111" then
			return x"0F";	-- D1L, RR
		else
			return x"00";
		end if;
	end function;
begin
	---------------------------------------------------------------------------
	-- jt51, driven by the CPU, or by the replay while I_SS_LOAD is high
	---------------------------------------------------------------------------
	ym_rst    <= I_RST or clr_run       when I_SS_LOAD = '0' else rp_rst or I_RST or clr_run;
	ym_cen    <= I_CEN                  when I_SS_LOAD = '0' else '1';
	ym_cen_p1 <= I_CEN_P1               when I_SS_LOAD = '0' else '1';
	ym_cs_n   <= I_CSn                  when I_SS_LOAD = '0' else not rp_wr;
	ym_wr_n   <= I_WRn                  when I_SS_LOAD = '0' else not rp_wr;
	ym_a0     <= I_A0                   when I_SS_LOAD = '0' else rp_a0;
	ym_din    <= I_DIN                  when I_SS_LOAD = '0' else rp_din;

	u_jt51 : jt51
	port map (
		rst     => ym_rst,
		clk     => I_MCKR,
		cen     => ym_cen,
		cen_p1  => ym_cen_p1,
		cs_n    => ym_cs_n,
		wr_n    => ym_wr_n,
		a0      => ym_a0,
		din     => ym_din,
		dout    => O_DOUT,
		ct1     => open,
		ct2     => open,
		irq_n   => open,
		sample  => open,
		left    => open,
		right   => open,
		xleft   => O_XLEFT,
		xright  => O_XRIGHT
	);

	---------------------------------------------------------------------------
	-- shadow of the CPU writes, which jt51 takes on the same I_MCKR edge
	---------------------------------------------------------------------------
	cpu_wr <= '1' when I_CSn = '0' and I_WRn = '0' and I_SS_LOAD = '0' and I_RST = '0' and clr_run = '0' else '0';

	p_shadow : process
	begin
		wait until rising_edge(I_MCKR);
		if I_RST = '1' then
			-- jt51 resets these, and its registers read 0 until written
			sel     <= (others=>'0');
			kon     <= (others=>(others=>'0'));
			pmd     <= (others=>'0');
			clr_run <= '1';
			clr_idx <= (others=>'0');
		elsif clr_run = '1' then
			clr_idx <= clr_idx + 1;
			if clr_idx = x"FF" then
				clr_run <= '0';
			end if;
		elsif cpu_wr = '1' then
			if I_A0 = '0' then
				sel <= I_DIN;
			elsif sel = x"08" then
				kon(to_integer(unsigned(I_DIN(2 downto 0)))) <= I_DIN(6 downto 3);
			elsif sel = x"19" and I_DIN(7) = '1' then
				pmd <= I_DIN(6 downto 0);
			end if;
		end if;
		if I_SS_LOAD = '1' then
			sel     <= ss_ld( 7 downto  0);
			for i in 0 to 7 loop
				kon(i) <= ss_ld(11+4*i downto 8+4*i);
			end loop;
			pmd     <= ss_ld(46 downto 40);
			clr_run <= ss_ld(47);
			clr_idx <= unsigned(ss_ld(55 downto 48));
		end if;
	end process;

	-- the RAM holds every register except 08 (key on) and PMD (19 with bit 7 set)
	ram_cpu_we <= '1' when cpu_wr = '1' and I_A0 = '1' and sel /= x"08" and not (sel = x"19" and I_DIN(7) = '1') else '0';

	-- RAM port: replay reads during a load, else the clear, else CPU writes
	ram_en <= '1' when I_SS_LOAD = '1' or clr_run = '1' else ram_cpu_we;
	ram_wr <= not I_SS_LOAD;
	ram_a  <= std_logic_vector(rp_idx(7 downto 0)) when I_SS_LOAD = '1' else
	          std_logic_vector(clr_idx)            when clr_run = '1' else
	          sel;
	ram_d  <= RESET_VAL(std_logic_vector(clr_idx)) when clr_run = '1' else I_DIN;

	u_ram : entity work.SS_DPRAM
	generic map (AW => 8)
	port map (
		I_CLK    => I_MCKR,
		I_EN     => ram_en,
		I_WR     => ram_wr,
		I_ADDR   => ram_a,
		I_DATA   => ram_d,
		O_DATA   => ram_q,
		I_SS_CLK => I_SS_CLK,
		I_SS_EN  => ss_ram_en,
		I_SS_WE  => I_SS_WE,
		I_SS_A   => I_SS_A(7 downto 0),
		I_SS_D   => I_SS_D,
		O_SS_Q   => ss_q_ram
	);

	---------------------------------------------------------------------------
	-- replay
	---------------------------------------------------------------------------
	-- value written for replay index rp_idx; ram_q holds the RAM entry from
	-- the RP_READ cycle on
	rp_val <= ram_q                                 when rp_idx(8) = '0' else
	          '1' & pmd                             when rp_idx(3 downto 0) = x"0" else
	          sel                                   when rp_idx(3 downto 0) = x"9" else
	          '0' & kon(to_integer(rp_idx(2 downto 0) - 1)) & std_logic_vector(rp_idx(2 downto 0) - 1);

	p_replay : process
	begin
		wait until rising_edge(I_MCKR);
		rp_wr <= '0';
		if I_SS_LOAD = '0' then
			rp     <= RP_IDLE;
			rp_rst <= '0';
		else
			case rp is
			when RP_IDLE =>
				rp_rst <= '1';
				rp_cnt <= (others=>'0');
				rp_idx <= (others=>'0');
				rp     <= RP_RESET;
			when RP_RESET =>
				-- the sound board latches have taken their saved values
				rp_cnt <= rp_cnt + 1;
				if rp_cnt = 7 then
					rp_rst <= '0';
					rp_cnt <= (others=>'0');
					if I_RST = '1' or clr_run = '1' then
						rp <= RP_DONE;	-- the chip was in reset at the save
					else
						rp <= RP_READ;
					end if;
				end if;
			when RP_READ =>
				rp <= RP_ADDR;
			when RP_ADDR =>
				-- select the register; the selected register itself goes last
				rp_wr  <= '1';
				rp_a0  <= '0';
				if rp_idx(8) = '0' then
					rp_din <= std_logic_vector(rp_idx(7 downto 0));
				elsif rp_idx(3 downto 0) = x"0" then
					rp_din <= x"19";
				elsif rp_idx(3 downto 0) = x"9" then
					rp_din <= sel;
				else
					rp_din <= x"08";
				end if;
				if rp_idx = "100001001" then
					rp <= RP_LAST;
				else
					rp <= RP_DATA;
				end if;
			when RP_DATA =>
				rp_wr  <= '1';
				rp_a0  <= '1';
				rp_din <= rp_val;
				rp     <= RP_WAIT;
			when RP_WAIT =>
				rp_cnt <= rp_cnt + 1;
				if rp_cnt = RP_GAP - 1 then
					rp_cnt <= (others=>'0');
					if rp_idx = x"07" then
						rp_idx <= rp_idx + 2;	-- 08, key on, is replayed per channel
					else
						rp_idx <= rp_idx + 1;
					end if;
					rp <= RP_READ;
				end if;
			when RP_LAST =>
				-- jt51 takes the last write on this edge
				rp <= RP_DONE;
			when RP_DONE =>
				null;
			end case;
		end if;
	end process;

	O_SS_BUSY <= '1' when I_SS_LOAD = '1' and rp /= RP_DONE else '0';

	---------------------------------------------------------------------------
	-- save state bus
	---------------------------------------------------------------------------
	ss_ram_en <= '1' when unsigned(I_SS_A(15 downto 8)) = to_unsigned(BASE_RAM / 256, 8) else '0';

	ss_cur(7 downto 0) <= sel;
	g_kon : for i in 0 to 7 generate
		ss_cur(11+4*i downto 8+4*i) <= kon(i);
	end generate;
	ss_cur(46 downto 40) <= pmd;
	ss_cur(47)           <= clr_run;
	ss_cur(55 downto 48) <= std_logic_vector(clr_idx);

	u_ss_regs : entity work.SS_REGS
	generic map (BASE => BASE_REG, BYTES => 7)
	port map (
		I_SS_CLK => I_SS_CLK, I_SS_A => I_SS_A, I_SS_WE => I_SS_WE, I_SS_D => I_SS_D, O_SS_Q => ss_q_reg,
		I_CUR    => ss_cur,
		O_SAVED  => ss_ld
	);

	O_SS_Q <= ss_q_ram or ss_q_reg;
end RTL;
