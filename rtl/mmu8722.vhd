---------------------------------------------------------------------------------
-- Commodore 128 MMU
--
-- for the C128 MiSTer FPGA core, by Erik Scheffers
---------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.std_logic_unsigned.all;
use ieee.numeric_std.all;

entity mmu8722 is
	port(
		-- config
		sys256k: in std_logic := '0';  -- "0" 128k system RAM, "1" 256k system RAM
		osmode: in std_logic := '0';   -- reset state for c128_n: "0" C128, "1" C64
		cpumode: in std_logic := '0';  -- reset state for z80_n: "0" Z80, "1" 8502

		-- bus
		clk: in std_logic;
		reset: in std_logic;
		enable: in std_logic;

		cs_io: in std_logic;  -- select IO registers at $D50x
		cs_lr: in std_logic;  -- select Load registers at $FF0x

		we: in std_logic;

		addr: in unsigned(15 downto 0);
		di: in unsigned(7 downto 0);
		do: out unsigned(7 downto 0);

		-- 6529 style bidir pins
		d4080i: in std_logic := '1';
		d4080o: out std_logic;
		exromi: in std_logic := '1';
		exromo: out std_logic;
		gamei: in std_logic := '1';
		gameo: out std_logic;
		fsdiri: in std_logic := '1';
		fsdiro: out std_logic;

		-- system config
		c128_n: out std_logic;              -- "0" C128, "1" C64
		z80_n: out std_logic;       	 	  	-- "0" Z80, "1" 8502
		rombank: out unsigned(1 downto 0);	-- "00" system rom  "01" internal rom "10" external rom "11" ram
		iosel: out std_logic;             	-- "0" select IO  "1" select rom/ram according to rombank

		-- translated address bus
		tAddr: out unsigned(15 downto 0);
		cpuBank: out unsigned(1 downto 0);
		vicBank: out unsigned(1 downto 0)
	);
end mmu8722;

architecture rtl of mmu8722 is

	subtype configReg is unsigned(7 downto 0);
	type configStore is array(3 downto 0) of configReg;

	signal reg_cr : configReg;
	signal reg_pcr : configStore;
	signal reg_cpu : std_logic;
	signal reg_cpu_s : std_logic;
	signal reg_fsdir : std_logic := '0';
	signal reg_exrom : std_logic := '0';
	signal reg_game : std_logic := '0';
	signal reg_d4080 : std_logic := '0';
	signal reg_os : std_logic;
	signal reg_os_s : std_logic;
	signal reg_unused06 : unsigned(1 downto 0);
	signal reg_vicbank : unsigned(1 downto 0);
	signal reg_commonH : std_logic;
	signal reg_commonL : std_logic;
	signal reg_commonSz : unsigned(1 downto 0);

	signal reg_p0hb : unsigned(3 downto 0);
	signal reg_p0h : unsigned(3 downto 0);
	signal reg_p0l : unsigned(7 downto 0);
	signal reg_p1hb : unsigned(3 downto 0);
	signal reg_p1h : unsigned(3 downto 0);
	signal reg_p1l : unsigned(7 downto 0) := X"01";

	signal fsdir : std_logic;
	signal d4080 : std_logic;

	signal page: unsigned(15 downto 8);
	signal systemMask: unsigned(1 downto 0);
	signal commonPageMask: unsigned(7 downto 0);
	subtype pageNumber is unsigned(7 downto 0);
	subtype bankNumber is unsigned(1 downto 0);
	signal cpuMask: bankNumber;
	signal swap0, swap1: boolean;

	function bankMask(p, commonMask: pageNumber; low, high: std_logic; mask: bankNumber) return bankNumber is
	begin
		if (high = '1' and (p and commonMask) = commonMask) or
		   (low = '1' and (p and commonMask) = X"00") then
			return "00";
		end if;
		return mask;
	end function;

	function romSelect(p: pageNumber; cr: configReg) return bankNumber is
	begin
		case p(7 downto 6) is
			when "11" => return cr(5 downto 4);
			when "10" => return cr(3 downto 2);
			when "01" => return cr(1) & cr(1);
			when others => return "11"; -- RAM
		end case;
	end function;

	function canSwap(p: pageNumber; bank: unsigned(3 downto 0); cr: configReg; mask: bankNumber) return boolean is
	begin
		return bank = ("00" & (cr(7 downto 6) and mask)) and romSelect(p, cr) = "11" and
		       (p(7 downto 4) /= X"D" or cr(0) = '1');
	end function;

begin

-- -----------------------------------------------------------------------
-- Write registers
-- -----------------------------------------------------------------------
	writeRegisters: process(clk)
	begin
		if rising_edge(clk) then
			-- write to registers
			if (reset = '1') then
				reg_pcr(0) <= (others => '0');
				reg_pcr(1) <= (others => '0');
				reg_pcr(2) <= (others => '0');
				reg_pcr(3) <= (others => '0');
				reg_cr <= (others => '0');
				reg_cpu <= cpumode;
				reg_fsdir <= cpumode or osmode;
				reg_exrom <= cpumode or osmode;
				reg_game <= cpumode or osmode;
				reg_d4080 <= cpumode or osmode;
				reg_os <= osmode;
				reg_unused06 <= (others => '0');
				reg_vicbank <= (others => '0');
				reg_commonH <= '0';
				reg_commonL <= '0';
				reg_commonSz <= (others => '0');
				reg_p0hb <= (others => '0');
				reg_p0h <= (others => '0');
				reg_p0l <= (others => '0');
				reg_p1hb <= (others => '0');
				reg_p1h <= (others => '0');
				reg_p1l <= X"01";
			elsif (we = '1' and enable = '1') then
				if (cs_lr = '1') then
					case addr(2 downto 0) is
					when "000" => reg_cr <= di;
					when "001" => reg_cr <= reg_pcr(0);
					when "010" => reg_cr <= reg_pcr(1);
					when "011" => reg_cr <= reg_pcr(2);
					when "100" => reg_cr <= reg_pcr(3);
					when others => null;
					end case;
				elsif (cs_io = '1') then
					case addr(7 downto 0) is
					when X"00" => reg_cr <= di;
					when X"01" => reg_pcr(0) <= di;
					when X"02" => reg_pcr(1) <= di;
					when X"03" => reg_pcr(2) <= di;
					when X"04" => reg_pcr(3) <= di;
					when X"05" => reg_cpu <= di(0);
									  reg_fsdir <= di(3);
									  reg_game <= di(4);
									  reg_exrom <= di(5);
									  reg_os <= di(6);
									  reg_d4080 <= di(7);
					when X"06" => reg_commonSz <= di(1 downto 0);
									  reg_commonL <= di(2);
									  reg_commonH <= di(3);
									  reg_unused06 <= di(5 downto 4);
									  reg_vicbank <= di(7 downto 6);
					when X"07" => reg_p0l <= di;
								  	  reg_p0h <= reg_p0hb;
					when X"08" => reg_p0hb <= di(3 downto 0);
					when X"09" => reg_p1l <= di;
								  	  reg_p1h <= reg_p1hb;
					when X"0A" => reg_p1hb <= di(3 downto 0);
					when others => null;
					end case;
				end if;
			end if;
		end if;
	end process;

-- -----------------------------------------------------------------------
-- Output
-- -----------------------------------------------------------------------
	d4080 <= d4080i and reg_d4080;
	d4080o <= d4080;
	gameo <= reg_game;
	exromo <= reg_exrom;
	fsdir <= fsdiri and reg_fsdir;
	fsdiro <= fsdir;

	system_control: process(clk)
	begin
		if rising_edge(clk) then
			if (reset = '1') then
				reg_cpu_s <= cpumode;
				reg_os_s <= osmode;
			elsif (enable = '1') then
				reg_cpu_s <= reg_cpu;
				reg_os_s  <= reg_os;
			end if;
		end if;
	end process;

	z80_n  <= reg_cpu_s;
	c128_n <= reg_os_s;

	systemMask <= sys256k & "1";
	commonPageMask <= "11111100" when reg_commonSz = "00" else  -- 00..03 / FC..FF = 1k
							"11110000" when reg_commonSz = "01" else  -- 00..0F / F0..FF = 4k
							"11100000" when reg_commonSz = "10" else  -- 00..1F / E0..FF = 8k
							"11000000";                               -- 00..3F / C0..FF =16k

	tAddr(7 downto 0) <= addr(7 downto 0);
	page <= addr(15 downto 8);
	cpuMask <= bankMask(page, commonPageMask, reg_commonL, reg_commonH, systemMask);

	-- A reverse swap requires a page match. Check RAM and bank eligibility
	-- on the programmed page in parallel with the CPU address comparison.
	swap0 <= canSwap(reg_p0l, reg_p0h, reg_cr,
	                 bankMask(reg_p0l, commonPageMask, reg_commonL, reg_commonH, systemMask));
	swap1 <= canSwap(reg_p1l, reg_p1h, reg_cr,
	                 bankMask(reg_p1l, commonPageMask, reg_commonL, reg_commonH, systemMask));

	vicBank <= reg_vicbank and systemMask;
	iosel <= reg_cr(0);

	translate_page: process(cpuMask, reg_cr, reg_cpu_s, reg_os, reg_p0h, reg_p0l, reg_p1h, reg_p1l, page, swap0, swap1)
	begin
		cpuBank <= reg_cr(7 downto 6) and cpuMask;
		tAddr(15 downto 8) <= page;
		romBank <= romSelect(page, reg_cr);

		if reg_cr(7 downto 6) = "00" and page(15 downto 12) = X"0" and reg_cpu_s = '0' then
			-- Z80 Bios
			cpuBank <= "00";
			tAddr(15 downto 12) <= X"D";
			romBank <= "00"; -- System ROM
		elsif page = X"01" and reg_os = '0' then
			cpuBank <= reg_p1h(1 downto 0) and cpuMask;
			tAddr(15 downto 8) <= reg_p1l;
			romBank <= "11"; -- RAM
		elsif page = X"00" and reg_os = '0' then
			cpuBank <= reg_p0h(1 downto 0) and cpuMask;
			tAddr(15 downto 8) <= reg_p0l;
			romBank <= "11"; -- RAM
		elsif swap1 and page = reg_p1l then
			tAddr(15 downto 8) <= X"01";
		elsif swap0 and page = reg_p0l then
			tAddr(15 downto 8) <= X"00";
		end if;
	end process;

-- -----------------------------------------------------------------------
-- Read registers
-- -----------------------------------------------------------------------
	readRegisters: process(clk)
	begin
		if rising_edge(clk) then
			if cs_io = '1' or cs_lr = '1' then
				case addr(7 downto 0) is
				when X"00" => do <= reg_cr;
				when X"01" => do <= reg_pcr(0);
				when X"02" => do <= reg_pcr(1);
				when X"03" => do <= reg_pcr(2);
				when X"04" => do <= reg_pcr(3);
				when X"05" => do <= d4080 & reg_os & exromi & gamei & fsdir & "11" & reg_cpu;
				when X"06" => do <= reg_vicbank & reg_unused06 & reg_commonH & reg_commonL & reg_commonSz;
				when X"07" => do <= reg_p0l;
				when X"08" => do <= "1111" & reg_p0h;
				when X"09" => do <= reg_p1l;
				when X"0A" => do <= "1111" & reg_p1h;
				when X"0B" => do <= "0" & sys256k & (not sys256k) & "00000";
				when others => do <= (others => '1');
				end case;
			end if;
		end if;
	end process;

end architecture;
