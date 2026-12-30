defmodule TeslaMate.Convert do
  @km_factor 0.62137119223733
  @km_factor_d Decimal.from_float(@km_factor)
  @ft_factor 3.28084
  @ft_factor_d Decimal.from_float(@ft_factor)

  alias Decimal, as: D

  def mph_to_kmh(nil), do: nil
  def mph_to_kmh(mph = %D{}), do: mph |> D.div(@km_factor_d) |> D.round()
  def mph_to_kmh(mph), do: round(mph / @km_factor)

  def miles_to_km(nil, _precision), do: nil
  def miles_to_km(mi = %D{}, p), do: mi |> D.div(@km_factor_d) |> D.round(p)
  def miles_to_km(mi, 0), do: round(mi / @km_factor)
  def miles_to_km(mi, precision), do: Float.round(mi / @km_factor, precision)

  def km_to_miles(nil, _precision), do: nil
  def km_to_miles(km = %D{}, p), do: km |> D.mult(@km_factor_d) |> D.round(p)
  def km_to_miles(km, 0), do: round(km * @km_factor)
  def km_to_miles(km, precision), do: Float.round(km * @km_factor, precision)

  def m_to_ft(nil), do: nil
  def m_to_ft(m = %D{}), do: D.mult(m, @ft_factor_d)
  def m_to_ft(m), do: m * @ft_factor

  def ft_to_m(nil), do: nil
  def ft_to_m(ft = %D{}), do: D.div(ft, @ft_factor_d)
  def ft_to_m(ft), do: ft / @ft_factor

  def celsius_to_fahrenheit(nil, _precision), do: nil
  def celsius_to_fahrenheit(c = %D{}, p), do: D.mult(c, 9) |> D.div(5) |> D.add(32) |> D.round(p)
  def celsius_to_fahrenheit(c, 0), do: round(c * 9 / 5 + 32)
  def celsius_to_fahrenheit(c, precision), do: Float.round(c * 9 / 5 + 32, precision)

  # GCJ-02 (火星坐标系) → WGS-84
  # Tesla 中国车辆的 native 坐标为 GCJ-02,导出 GPX 等场景需转回 WGS-84
  @gcj_a 6378245.0
  @gcj_ee 0.006693421622965943

  def to_wgs84(lat, lng, coord_type) do
    if gcj02?(coord_type) do
      gcj02_to_wgs84(to_float(lat), to_float(lng))
    else
      {to_float(lat), to_float(lng)}
    end
  end

  defp gcj02?(coord_type) when is_binary(coord_type) do
    coord_type |> String.upcase() |> String.replace(["-", "_"], "") |> String.starts_with?("GCJ")
  end

  defp gcj02?(_), do: false

  def gcj02_to_wgs84(lat, lng) when is_number(lat) and is_number(lng) do
    dlat = gcj_transform_lat(lng - 105.0, lat - 35.0)
    dlng = gcj_transform_lng(lng - 105.0, lat - 35.0)
    radlat = lat / 180.0 * :math.pi()
    magic = :math.sin(radlat)
    magic = 1 - @gcj_ee * magic * magic
    sqrtmagic = :math.sqrt(magic)

    dlat = dlat * 180.0 / ((@gcj_a * (1 - @gcj_ee)) / (magic * sqrtmagic) * :math.pi())
    dlng = dlng * 180.0 / (@gcj_a / sqrtmagic * :math.cos(radlat) * :math.pi())

    {lat - dlat, lng - dlng}
  end

  defp gcj_transform_lat(x, y) do
    ret =
      -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y +
        0.2 * :math.sqrt(abs(x)) + (20.0 * :math.sin(6.0 * x * :math.pi()) +
          20.0 * :math.sin(2.0 * x * :math.pi())) * 2.0 / 3.0

    ret + (20.0 * :math.sin(y * :math.pi()) + 40.0 * :math.sin(y / 3.0 * :math.pi())) * 2.0 / 3.0 +
      (160.0 * :math.sin(y / 12.0 * :math.pi()) + 320 * :math.sin(y * :math.pi() / 30.0)) * 2.0 / 3.0
  end

  defp gcj_transform_lng(x, y) do
    ret =
      300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * :math.sqrt(abs(x)) +
        (20.0 * :math.sin(6.0 * x * :math.pi()) + 20.0 * :math.sin(2.0 * x * :math.pi())) * 2.0 / 3.0

    ret + (20.0 * :math.sin(x * :math.pi()) + 40.0 * :math.sin(x / 3.0 * :math.pi())) * 2.0 / 3.0 +
      (150.0 * :math.sin(x / 12.0 * :math.pi()) + 300.0 * :math.sin(x / 30.0 * :math.pi())) * 2.0 / 3.0
  end

  defp to_float(%D{} = d), do: D.to_float(d)
  defp to_float(n) when is_number(n), do: n * 1.0

  @minute 60
  @hour @minute * 60
  @day @hour * 24
  @week @day * 7
  @divisor [@week, @day, @hour, @minute, 1]

  def sec_to_str(sec) when is_number(sec) do
    {_, [s, m, h, d, w]} =
      Enum.reduce(@divisor, {sec, []}, fn divisor, {n, acc} ->
        {rem(n, divisor), [div(n, divisor) | acc]}
      end)

    ["#{w} wk", "#{d} d", "#{h} h", "#{m} min", "#{s} s"]
    |> Enum.reject(&String.starts_with?(&1, "0"))
    |> Enum.take(2)
  end
end
