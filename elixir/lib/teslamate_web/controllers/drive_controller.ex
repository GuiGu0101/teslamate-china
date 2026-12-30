defmodule TeslaMateWeb.DriveController do
  use TeslaMateWeb, :controller

  require Logger
  import Ecto.Query

  alias TeslaMate.Log.{Drive, Position}
  alias TeslaMate.{Convert, Repo}

  def gpx(conn, %{"id" => id}) do
    drive =
      Drive
      |> Repo.get(id)
      |> Repo.preload(positions: from(p in Position, order_by: p.date))

    case drive do
      nil -> conn |> send_resp(404, "Drive not found")
      drive -> send_gpx_file(conn, drive)
    end
  end

  def kml(conn, %{"id" => id} = params) do
    drive =
      Drive
      |> Repo.get(id)
      |> Repo.preload(positions: from(p in Position, order_by: p.date))

    case drive do
      nil ->
        conn |> send_resp(404, "Drive not found")

      drive ->
        if params["tour"] == "true" do
          send_kml_file(conn, drive, "tour.kml", tour: build_tour(drive.positions))
        else
          send_kml_file(conn, drive, "kml.kml", [])
        end
    end
  end

  # 航迹回放:为每个轨迹点生成一对 相机 FlyTo + 车辆 AnimatedUpdate,
  # 两者顺序执行,镜头与车辆时长各占一半。
  # 整条行程压缩到 120 秒内播完(不超过 120 秒的行程按真实时间回放),
  # 各段时长按同一倍速缩放,速度变化仍与实际时速一致。
  @tour_total_duration 60

  defp build_tour(positions) do
    points =
      for p <- positions do
        {lat, lng} = Convert.to_wgs84(p.latitude, p.longitude, p.coord_type)
        %{lat: lat, lng: lng, date: p.date, speed: p.speed || 0}
      end
      |> smooth_speeds()
      |> trim_edges()

    total =
      case {List.first(points), List.last(points)} do
        {nil, _} -> 0
        {a, b} -> max(DateTime.diff(b.date, a.date, :millisecond), 0)
      end

    # 倍速系数:总时长超过 60 秒则整体压缩到 60 秒
    scale = if total > @tour_total_duration * 1000, do: total / (@tour_total_duration * 1000), else: 1.0

    start_date = points |> List.first() |> Map.get(:date)

    # 速度(±15s 窗口平均)自适应采样:低速密采样(看清路况变化),
    # 高速疏采样(画面不抽搐)。起步前 45 秒进一步加密采样并放慢回放
    sampled = adaptive_sample(points)

    stops =
      sampled
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [a, b] ->
        %{
          lat: a.lat,
          lng: a.lng,
          heading: bearing(a.lat, a.lng, b.lat, b.lng),
          duration: DateTime.diff(b.date, a.date, :millisecond) / 1000 / scale,
          range: view_range(a.speed, a.sdev),
          dist: distance_m(a.lat, a.lng, b.lat, b.lng),
          speed: a.speed,
          sdev: a.sdev,
          date: a.date
        }
      end)
      |> smooth_stops()

    # 镜头时长按目标倍速分配(相对真实时间):起步段 10 倍速(稳而不拖),
    # 频繁变速/低速 20 倍速,普通 40 倍速,高速 60~100 倍速快速略过;
    # 高空的段稍加时间;总时长归一化到 120s
    total_weight =
      stops
      |> Enum.map(fn s -> s.duration / playback_mult(s, start_date) * :math.pow(s.range / 150, 0.3) end)
      |> Enum.sum()

    Enum.map(stops, fn stop ->
      w = stop.duration / playback_mult(stop, start_date) * :math.pow(stop.range / 150, 0.3)
      dur = if total_weight > 0, do: w * @tour_total_duration / total_weight, else: stop.duration
      %{stop | duration: dur |> Float.round(2) |> max(0.1)}
    end)
  end

  # 目标回放倍速(相对真实时间):越大播放越快、占用时间越少
  defp playback_mult(stop, start_date) do
    startup? = start_date && DateTime.diff(stop.date, start_date, :second) < 120

    cond do
      startup? -> 10.0
      stop.speed >= 100 -> 250.0
      stop.speed >= 80 -> 180.0
      stop.speed >= 60 -> 100.0
      stop.speed < 30 or stop.sdev >= 25 -> 20.0
      true -> 40.0
    end
  end

  # 把单点时速替换为 ±60 秒时间窗的平均时速和波动度(标准差),
  # 消除单点抖动/毛刺对采样和镜头高度的影响。
  # 前缀和 + 二分查找,O(n log n)
  @speed_window_seconds 60

  defp smooth_speeds([]), do: []

  defp smooth_speeds(points) do
    dates = points |> Enum.map(&DateTime.to_unix(&1.date, :millisecond)) |> :array.from_list()
    arr = :array.from_list(points)
    n = :array.size(arr)

    {pre_sum, pre_sq, _} =
      points
      |> Enum.reduce({:array.new(), :array.new(), 0}, fn p, {ps, pq, i} ->
        s = p.speed || 0
        {:array.set(i, s, ps), :array.set(i, s * s, pq), i + 1}
      end)

    pre_sum = prefix_sums(pre_sum, n)
    pre_sq = prefix_sums(pre_sq, n)

    for i <- 0..(n - 1) do
      t = :array.get(i, dates)
      lo = lower_bound(dates, t - @speed_window_seconds * 1000, 0, n - 1)
      hi = lower_bound(dates, t + @speed_window_seconds * 1000 + 1, 0, n - 1) - 1
      cnt = hi - lo + 1
      sum = :array.get(hi, pre_sum) - if(lo > 0, do: :array.get(lo - 1, pre_sum), else: 0)
      sq = :array.get(hi, pre_sq) - if(lo > 0, do: :array.get(lo - 1, pre_sq), else: 0)
      mean = sum / cnt
      var = max(sq / cnt - mean * mean, 0)

      :array.get(i, arr)
      |> Map.merge(%{speed: mean, sdev: :math.sqrt(var)})
    end
  end

  defp prefix_sums(arr, n) do
    {out, _} =
      0..(n - 1)
      |> Enum.map_reduce(0, fn i, acc ->
        acc = acc + :array.get(i, arr)
        {acc, acc}
      end)

    :array.from_list(out)
  end

  # 第一个 >= target 的下标(二分)
  defp lower_bound(arr, target, lo, hi) when lo >= hi, do: if(:array.get(hi, arr) >= target, do: hi, else: hi + 1)

  defp lower_bound(arr, target, lo, hi) do
    mid = div(lo + hi, 2)

    if :array.get(mid, arr) >= target do
      lower_bound(arr, target, lo, mid)
    else
      lower_bound(arr, target, mid + 1, hi)
    end
  end

  # 按速度自适应采样:以"采样间距"为目标累积距离,间距随速度增大。
  # spacing = clamp(25 + 速度×2, 25, 400) 米;起步 45 秒内间距减半加密
  defp adaptive_sample([]), do: []

  defp adaptive_sample([first | rest]) do
    start = first.date

    {samples, acc, _} =
      Enum.reduce(rest, {[first], 0, first}, fn p, {samples, acc, prev} ->
        acc = acc + distance_m(prev.lat, prev.lng, p.lat, p.lng)
        spacing = (25 + max(p.speed || 0, 0) * 2) |> min(400) |> max(25)

        spacing =
          if DateTime.diff(p.date, start, :second) < 120,
            do: max(spacing * 0.5, 25),
            else: spacing

        last_kept = hd(samples)

        if acc >= spacing and distance_m(last_kept.lat, last_kept.lng, p.lat, p.lng) >= 12 do
          {[p | samples], 0, p}
        else
          {samples, acc, p}
        end
      end)

    samples |> Enum.reverse() |> ensure_last(rest)
  end

  # 保证最后一个轨迹点总在采样里(段时长计算到行程结束)
  defp ensure_last([_ | _] = sampled, []), do: sampled

  defp ensure_last(sampled, rest) do
    case {List.last(sampled), List.last(rest)} do
      {a, b} when a != b -> sampled ++ [b]
      _ -> sampled
    end
  end

  # 两点间球面距离(米)
  defp distance_m(lat1, lng1, lat2, lng2) do
    r = 6371000.0
    p1 = lat1 * :math.pi() / 180
    p2 = lat2 * :math.pi() / 180
    dp = (lat2 - lat1) * :math.pi() / 180
    dl = (lng2 - lng1) * :math.pi() / 180

    h =
      :math.sin(dp / 2) * :math.sin(dp / 2) +
        :math.cos(p1) * :math.cos(p2) * :math.sin(dl / 2) * :math.sin(dl / 2)

    2 * r * :math.atan2(:math.sqrt(h), :math.sqrt(1 - h))
  end

  # 平滑相机姿态:距离和方位角分别做指数平滑。
  # 方位角按圆周处理(向量平均),避免 359°↔1° 跳变;
  # 堵车时速度/方向频繁跳变不再导致画面抖动
  defp smooth_stops(stops) do
    {result, _} =
      Enum.map_reduce(stops, nil, fn stop, prev ->
        {heading, range} =
          case prev do
            nil ->
              {stop.heading, stop.range}

            {prev_h, prev_r} ->
              # 位移过小(停车/GPS 漂移)时方位角不可靠,保持上一段朝向
              if stop.dist < 15 do
                {prev_h, 0.7 * prev_r + 0.3 * stop.range}
              else
                rad = prev_h * :math.pi() / 180
                new_rad = stop.heading * :math.pi() / 180

                h =
                  :math.atan2(
                    0.7 * :math.sin(rad) + 0.3 * :math.sin(new_rad),
                    0.7 * :math.cos(rad) + 0.3 * :math.cos(new_rad)
                  ) * 180 / :math.pi()

                h = if h < 0, do: h + 360, else: h
                {h, 0.7 * prev_r + 0.3 * stop.range}
              end
          end

        {%{stop | heading: Float.round(heading, 1), range: Float.round(range, 0)},
         {heading, range}}
      end)

    result
  end

  # 相机距离随速度缩放:60km/h 以下贴地看细节,超过后按超出部分升高镜头。
  # 稳定高速(波动小)进一步拉高,快速略过长直路段
  defp view_range(speed_kmh, sdev) do
    speed = (speed_kmh || 0) |> max(0)

    cond do
      speed <= 60 ->
        150.0

      sdev != nil and sdev < 10 and speed >= 90 ->
        (150.0 + (speed - 60) * 35) |> min(4500) |> Float.round(0)

      true ->
        (150.0 + (speed - 60) * 25) |> min(4000) |> Float.round(0)
    end
  end

  # 裁掉首尾未起步/已停稳的停车段(相对端点位移 <25m),
  # 这些点的 GPS 漂移会导致开头/结尾相机朝向和位置跳动
  defp trim_edges([]), do: []

  defp trim_edges(points) do
    first = List.first(points)
    last = List.last(points)

    leading =
      Enum.find_index(points, fn p -> distance_m(first.lat, first.lng, p.lat, p.lng) >= 25 end) || 0

    trailing =
      Enum.find_index(Enum.reverse(points), fn p ->
        distance_m(last.lat, last.lng, p.lat, p.lng) >= 25
      end) || 0

    points |> Enum.drop(leading) |> Enum.drop(-trailing) |> Enum.uniq_by(& &1.date)
  end

  defp bearing(lat1, lng1, lat2, lng2) do
    phi1 = lat1 * :math.pi() / 180
    phi2 = lat2 * :math.pi() / 180
    dl = (lng2 - lng1) * :math.pi() / 180

    y = :math.sin(dl) * :math.cos(phi2)
    x = :math.cos(phi1) * :math.sin(phi2) - :math.sin(phi1) * :math.cos(phi2) * :math.cos(dl)

    deg = :math.atan2(y, x) * 180 / :math.pi()
    if(deg < 0, do: deg + 360, else: deg)
  end

  defp send_kml_file(conn, drive, template, extra) do
    filename = if template == "tour.kml", do: "#{drive.start_date}-tour.kml", else: "#{drive.start_date}.kml"

    conn
    |> put_resp_content_type("application/vnd.google-earth.kml+xml")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> render(template, [drive: drive] ++ extra)
  end

  defp send_gpx_file(conn, drive) do
    filename = "#{drive.start_date}.gpx"

    conn
    |> put_resp_content_type("application/xml")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> render("gpx.xml", drive: drive)
  end
end
