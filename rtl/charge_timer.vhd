library ieee;
use ieee.std_logic_1164.all;

-- Approximate charge retention in machine cycles, independent of CPU speed.
entity charge_timer is
	generic (short_ticks, long_ticks : positive);
	port (
		clk, reset, tick : in std_logic;
		drive, high, long_hold : in std_logic;
		charged : out std_logic
	);
end entity;

architecture rtl of charge_timer is
	signal remaining : natural range 0 to long_ticks;
begin
	charged <= '1' when remaining /= 0 else '0';

	process(clk)
	begin
		if rising_edge(clk) then
			if reset = '1' or (drive = '1' and high = '0') then
				remaining <= 0;
			elsif drive = '1' then
				if long_hold = '1' then
					remaining <= long_ticks;
				else
					remaining <= short_ticks;
				end if;
			elsif tick = '1' and remaining /= 0 then
				remaining <= remaining - 1;
			end if;
		end if;
	end process;
end architecture;
