--	(c) 2020 d18c7db(a)hotmail
--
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

library ieee;
	use ieee.std_logic_1164.all;
	use ieee.numeric_std.all;

entity CRAMS is
	port(
		I_MCKR				: in	std_logic;
		I_UDSn				: in	std_logic;
		I_LDSn				: in	std_logic;
		I_CRAMn				: in	std_logic;
		I_BR_Wn				: in	std_logic;
		I_CRA					: in	std_logic_vector( 9 downto 0);
		I_DB					: in	std_logic_vector(15 downto 0);
		O_DB					: out	std_logic_vector(15 downto 0);

		-- save state port, used only while the core clocks are stopped
		-- I_SS_A(10) picks the RAM: 0 CRAM_U, 1 CRAM_L
		I_SS_CLK				: in	std_logic := '0';
		I_SS_EN				: in	std_logic := '0';
		I_SS_WE				: in	std_logic := '0';
		I_SS_A				: in	std_logic_vector(10 downto 0) := (others=>'0');
		I_SS_D				: in	std_logic_vector( 7 downto 0) := (others=>'0');
		O_SS_Q				: out	std_logic_vector( 7 downto 0)
	);
end CRAMS;

architecture RTL of CRAMS is
	signal
		sl_CRAM_CS_U,
		sl_CRAM_CS_L,
		sl_CRAMWRn
								: std_logic := '1';

	type RAM_ARRAY_1Kx8 is array (0 to 1023) of std_logic_vector(7 downto 0);
	shared variable CRAM_U : RAM_ARRAY_1Kx8:=(others=>(others=>'0'));
	shared variable CRAM_L : RAM_ARRAY_1Kx8:=(others=>(others=>'0'));
	signal
		ss_q_u,
		ss_q_l
								: std_logic_vector(7 downto 0) := (others=>'0');
	signal
		ss_en_u,
		ss_en_l,
		ss_sel_u,
		ss_sel_l
								: std_logic := '0';
	-- Ask Xilinx synthesis to use block RAMs if possible
	attribute ram_style : string;
	attribute ram_style of CRAM_U : variable is "block";
	attribute ram_style of CRAM_L : variable is "block";
	-- Ask Quartus synthesis to use block RAMs if possible
	attribute ramstyle : string;
	attribute ramstyle of CRAM_U : variable is "M10K";
	attribute ramstyle of CRAM_L : variable is "M10K";
begin
	------------------------
	-- sheet 15 Color RAM --
	------------------------

	-- gates 7W, 11P
	sl_CRAM_CS_U	<= I_UDSn and (not I_CRAMn);
	sl_CRAM_CS_L	<= I_LDSn and (not I_CRAMn);

	-- gate 7X
	sl_CRAMWRn	<= I_CRAMn or I_BR_Wn;

	-- 10L, 10M RAM
	p_CRAM_U : process
	begin
		wait until rising_edge(I_MCKR);
		if sl_CRAM_CS_U = '0' then
			if sl_CRAMWRn = '0' then
				CRAM_U(to_integer(unsigned(I_CRA))) := I_DB(15 downto 8);
			else
				O_DB(15 downto 8) <= CRAM_U(to_integer(unsigned(I_CRA)));
			end if;
		end if;
	end process;

	-- 9L, 9M
	p_CRAM_L : process
	begin
		wait until rising_edge(I_MCKR);
		if sl_CRAM_CS_L = '0' then
			if sl_CRAMWRn = '0' then
				CRAM_L(to_integer(unsigned(I_CRA))) := I_DB( 7 downto 0);
			else
				O_DB( 7 downto 0) <= CRAM_L(to_integer(unsigned(I_CRA)));
			end if;
		end if;
	end process;

	-------------------------
	-- save state port     --
	-------------------------
	ss_en_u <= I_SS_EN and not I_SS_A(10);
	ss_en_l <= I_SS_EN and     I_SS_A(10);

	p_SS_U : process
	begin
		wait until rising_edge(I_SS_CLK);
		ss_sel_u <= ss_en_u;
		if ss_en_u = '1' then
			if I_SS_WE = '1' then
				CRAM_U(to_integer(unsigned(I_SS_A(9 downto 0)))) := I_SS_D;
			else
				ss_q_u <= CRAM_U(to_integer(unsigned(I_SS_A(9 downto 0))));
			end if;
		end if;
	end process;

	p_SS_L : process
	begin
		wait until rising_edge(I_SS_CLK);
		ss_sel_l <= ss_en_l;
		if ss_en_l = '1' then
			if I_SS_WE = '1' then
				CRAM_L(to_integer(unsigned(I_SS_A(9 downto 0)))) := I_SS_D;
			else
				ss_q_l <= CRAM_L(to_integer(unsigned(I_SS_A(9 downto 0))));
			end if;
		end if;
	end process;

	O_SS_Q <=
		ss_q_u when ss_sel_u = '1' else
		ss_q_l when ss_sel_l = '1' else
		(others=>'0');
end RTL;
