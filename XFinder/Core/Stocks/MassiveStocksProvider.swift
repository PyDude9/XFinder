import Foundation

/// Massive's personal Basic plans expose historical daily bars for eligible tickers.
struct MassiveStocksProvider: StocksProvider {
    let id = "massive-daily"
    let supportedRanges: [StockChartRange] = [.oneWeek, .oneMonth, .threeMonths, .oneYear]
    var attribution: StocksProviderAttribution {
        .init(providerId: id, serviceName: "Massive", noticeKey: "Giá đóng cửa theo ngày")
    }

    private let apiKey: String
    private let now: @Sendable () -> Date
    private let fetch: TwelveDataStocksProvider.Fetch

    init(apiKey: String, now: @escaping @Sendable () -> Date = { Date() },
         fetch: @escaping TwelveDataStocksProvider.Fetch = { request in
             let (data, response) = try await URLSession.shared.data(for: request)
             return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
         }) {
        self.apiKey = apiKey
        self.now = now
        self.fetch = fetch
    }

    func searchSymbols(query: String) async throws -> [StockAssetDescriptor] {
        StocksWatchlistCatalog.search(query)
    }

    func fetchQuotes(for assets: [StockAssetDescriptor]) async throws -> StocksBatchResult {
        var quotes: [String: StockQuote] = [:]
        var errors: [String: StocksError] = [:]
        for asset in assets {
            try Task.checkCancellation()
            do {
                quotes[asset.id] = try await quote(for: asset)
            } catch let error as StocksError {
                errors[asset.id] = error
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                errors[asset.id] = error.code == .timedOut ? .timeout : .networkUnavailable
            }
        }
        return StocksBatchResult(quotes: quotes, errorsByAssetId: errors)
    }

    private func quote(for asset: StockAssetDescriptor) async throws -> StockQuote {
        let ticker: String
        switch asset.kind {
        case .index:
            guard asset.id == StocksWatchlistCatalog.sp500Index.id else { throw StocksError.symbolNotFound(asset.shortTicker) }
            ticker = "I:SPX"
        case .crypto:
            guard asset.id == StocksWatchlistCatalog.bitcoinSpot.id else { throw StocksError.symbolNotFound(asset.shortTicker) }
            ticker = "X:BTCUSD"
        case .equity, .etf:
            guard asset.currency == "USD", asset.timeZoneIdentifier == "America/New_York" else {
                throw StocksError.symbolNotFound(asset.shortTicker)
            }
            ticker = asset.shortTicker
        }
        guard !ticker.isEmpty, ticker.utf8.count <= 32,
              ticker.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 58 || $0 == 45 }) else {
            throw StocksError.symbolNotFound(asset.shortTicker)
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = asset.timeZone
        let fetchedAt = now()
        let today = calendar.startOfDay(for: fetchedAt)
        guard let from = calendar.date(byAdding: .day, value: -370, to: today),
              let to = calendar.date(byAdding: .day, value: -1, to: today) else { throw StocksError.invalidData }
        let dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.timeZone = calendar.timeZone
        dateFormat.dateFormat = "yyyy-MM-dd"

        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "api.massive.com"
        endpoint.path = "/v2/aggs/ticker/\(ticker)/range/1/day/\(dateFormat.string(from: from))/\(dateFormat.string(from: to))"
        endpoint.queryItems = [.init(name: "sort", value: "asc"), .init(name: "limit", value: "400")]
        guard let url = endpoint.url else { throw StocksError.invalidData }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let (data, status) = try await fetch(request)
        switch status {
        case 200..<300: break
        case 401, 403: throw StocksError.accessRequired
        case 404: throw StocksError.symbolNotFound(asset.shortTicker)
        case 429: throw StocksError.rateLimited
        case 500...599: throw StocksError.networkUnavailable
        default: throw StocksError.invalidData
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.ticker == ticker, let results = response.results else { throw StocksError.invalidData }
        var daily: [Date: Double] = [:]
        for entry in results.prefix(400) where entry.c.isFinite && entry.c > 0 {
            let date = Date(timeIntervalSince1970: entry.t / 1000)
            if date >= from && date < today { daily[date] = entry.c }
        }
        let points = daily.map { StockPricePoint(timestamp: $0.key, price: $0.value) }
            .sorted { $0.timestamp < $1.timestamp }
        guard let last = points.last else { throw StocksError.invalidData }
        let week = calendar.date(byAdding: .day, value: -6, to: last.timestamp) ?? last.timestamp
        let month = calendar.date(byAdding: .day, value: -29, to: last.timestamp) ?? last.timestamp
        let threeMonths = calendar.date(byAdding: .day, value: -92, to: last.timestamp) ?? last.timestamp
        return StockQuote(asset: asset, price: last.price, previousClose: points.dropLast().last?.price,
                          quotedAt: last.timestamp, fetchedAt: fetchedAt,
                          sessionState: asset.kind == .crypto ? .continuous24x7 : .unknown,
                          changeBasis: asset.kind == .crypto ? .utcMidnight : .previousClose,
                          sourceName: attribution.serviceName, supportedRanges: supportedRanges,
                          seriesByRange: [.oneWeek: points.filter { $0.timestamp >= week },
                                          .oneMonth: points.filter { $0.timestamp >= month },
                                          .threeMonths: points.filter { $0.timestamp >= threeMonths },
                                          .oneYear: points])
    }

    private struct Response: Decodable {
        let ticker: String?
        let results: [Bar]?
    }

    private struct Bar: Decodable {
        let c: Double
        let t: Double
    }
}

/// Free zero-key market data provider backed by Yahoo Finance's public chart JSON API.
/// Used automatically when no paid Massive API key is configured so Stocks & charts work out of the box.
struct YahooFinanceStocksProvider: StocksProvider {
    let id = "yahoo-chart"
    let supportedRanges: [StockChartRange] = [.oneDay, .oneWeek, .oneMonth, .threeMonths, .oneYear]
    var attribution: StocksProviderAttribution {
        .init(providerId: id, serviceName: "Yahoo Finance", noticeKey: "Giá tham khảo miễn phí")
    }

    private let now: @Sendable () -> Date
    private let fetch: TwelveDataStocksProvider.Fetch

    init(
        now: @escaping @Sendable () -> Date = { Date() },
        fetch: @escaping TwelveDataStocksProvider.Fetch = { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    ) {
        self.now = now
        self.fetch = fetch
    }

    func searchSymbols(query: String) async throws -> [StockAssetDescriptor] {
        StocksWatchlistCatalog.search(query)
    }

    func fetchQuotes(for assets: [StockAssetDescriptor]) async throws -> StocksBatchResult {
        var quotes: [String: StockQuote] = [:]
        var errors: [String: StocksError] = [:]
        try await withThrowingTaskGroup(of: (String, Result<StockQuote, StocksError>).self) { group in
            for asset in assets {
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        return (asset.id, .success(try await self.quote(for: asset)))
                    } catch let error as StocksError {
                        return (asset.id, .failure(error))
                    } catch let error as URLError {
                        if error.code == .cancelled { throw CancellationError() }
                        return (asset.id, .failure(error.code == .timedOut ? .timeout : .networkUnavailable))
                    }
                }
            }
            for try await (id, outcome) in group {
                switch outcome {
                case .success(let q): quotes[id] = q
                case .failure(let e): errors[id] = e
                }
            }
        }
        return StocksBatchResult(quotes: quotes, errorsByAssetId: errors)
    }

    private func yahooSymbol(for asset: StockAssetDescriptor) -> String {
        if asset.id == StocksWatchlistCatalog.shopifyNYSE.id { return "SHOP" }
        return asset.providerCode
    }

    private func quote(for asset: StockAssetDescriptor) async throws -> StockQuote {
        let ticker = yahooSymbol(for: asset)
        guard !ticker.isEmpty, ticker.utf8.count <= 32,
              ticker.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || [45, 46, 94].contains($0) }) else {
            throw StocksError.symbolNotFound(asset.shortTicker)
        }

        async let yearlyTask = fetchChart(ticker: ticker, range: "1y", interval: "1d")
        async let weeklyTask = try? fetchChart(ticker: ticker, range: "5d", interval: "1h")
        async let intradayTask = try? fetchChart(ticker: ticker, range: "1d", interval: "5m")

        let yearly = try await yearlyTask
        let weekly = await weeklyTask
        let intraday = await intradayTask
        let fetchedAt = now()

        let yearlyPoints = Self.extractPoints(from: yearly)
        let weeklyPoints = weekly.map(Self.extractPoints(from:)) ?? []
        let intradayPoints = intraday.map(Self.extractPoints(from:)) ?? []
        guard let lastDaily = yearlyPoints.last ?? weeklyPoints.last ?? intradayPoints.last else {
            throw StocksError.invalidData
        }

        let livePrice = intraday?.meta.regularMarketPrice
            ?? weekly?.meta.regularMarketPrice
            ?? yearly.meta.regularMarketPrice
            ?? lastDaily.price
        let previousClose = intraday?.meta.chartPreviousClose
            ?? intraday?.meta.previousClose
            ?? yearly.meta.regularMarketPreviousClose
            ?? yearlyPoints.dropLast().last?.price

        let quotedAt: Date = {
            if let t = intraday?.meta.regularMarketTime ?? weekly?.meta.regularMarketTime ?? yearly.meta.regularMarketTime {
                return Date(timeIntervalSince1970: t)
            }
            return intradayPoints.last?.timestamp ?? weeklyPoints.last?.timestamp ?? lastDaily.timestamp
        }()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = asset.timeZone
        let anchor = lastDaily.timestamp
        let weekCutoff = calendar.date(byAdding: .day, value: -7, to: anchor) ?? anchor
        let monthCutoff = calendar.date(byAdding: .day, value: -31, to: anchor) ?? anchor
        let threeMonthCutoff = calendar.date(byAdding: .day, value: -92, to: anchor) ?? anchor

        let weekSeries = weeklyPoints.count >= 4 ? weeklyPoints : yearlyPoints.filter { $0.timestamp >= weekCutoff }
        let daySeries: [StockPricePoint] = {
            if intradayPoints.count >= 4 { return intradayPoints }
            if weeklyPoints.count >= 4 {
                let dayCutoff = calendar.date(byAdding: .hour, value: -24, to: weeklyPoints.last!.timestamp) ?? weeklyPoints.last!.timestamp
                let recent = weeklyPoints.filter { $0.timestamp >= dayCutoff }
                if recent.count >= 2 { return recent }
            }
            if intradayPoints.count >= 2 { return intradayPoints }
            return Array(yearlyPoints.suffix(2))
        }()

        let seriesByRange: [StockChartRange: [StockPricePoint]] = [
            .oneDay: daySeries,
            .oneWeek: weekSeries,
            .oneMonth: yearlyPoints.filter { $0.timestamp >= monthCutoff },
            .threeMonths: yearlyPoints.filter { $0.timestamp >= threeMonthCutoff },
            .oneYear: yearlyPoints,
        ]

        return StockQuote(
            asset: asset,
            price: livePrice,
            previousClose: previousClose,
            quotedAt: quotedAt,
            fetchedAt: fetchedAt,
            sessionState: asset.kind == .crypto ? .continuous24x7 : .unknown,
            changeBasis: asset.kind == .crypto ? .rolling24Hours : .previousClose,
            sourceName: attribution.serviceName,
            supportedRanges: supportedRanges,
            seriesByRange: seriesByRange
        )
    }

    private func fetchChart(ticker: String, range: String, interval: String) async throws -> ChartResult {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "query1.finance.yahoo.com"
        components.path = "/v8/finance/chart/\(ticker)"
        components.queryItems = [
            .init(name: "range", value: range),
            .init(name: "interval", value: interval),
        ]
        guard let url = components.url else { throw StocksError.invalidData }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")

        let (data, status) = try await fetch(request)
        switch status {
        case 200..<300: break
        case 404: throw StocksError.symbolNotFound(ticker)
        case 429: throw StocksError.rateLimited
        case 500...599: throw StocksError.networkUnavailable
        default: throw StocksError.invalidData
        }
        guard let envelope = try? JSONDecoder().decode(ChartEnvelope.self, from: data),
              let first = envelope.chart.result?.first else {
            throw StocksError.invalidData
        }
        return first
    }

    private static func extractPoints(from result: ChartResult) -> [StockPricePoint] {
        guard let timestamps = result.timestamp,
              let closes = result.indicators?.quote?.first?.close else { return [] }
        let count = min(timestamps.count, closes.count)
        var points: [StockPricePoint] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            guard let c = closes[i], c.isFinite, c > 0 else { continue }
            points.append(StockPricePoint(timestamp: Date(timeIntervalSince1970: timestamps[i]), price: c))
        }
        return points.sorted { $0.timestamp < $1.timestamp }
    }

    private struct ChartEnvelope: Decodable {
        let chart: ChartBody
    }

    private struct ChartBody: Decodable {
        let result: [ChartResult]?
    }

    private struct ChartResult: Decodable {
        let meta: ChartMeta
        let timestamp: [Double]?
        let indicators: ChartIndicators?
    }

    private struct ChartMeta: Decodable {
        let regularMarketPrice: Double?
        let chartPreviousClose: Double?
        let previousClose: Double?
        let regularMarketPreviousClose: Double?
        let regularMarketTime: Double?
    }

    private struct ChartIndicators: Decodable {
        let quote: [ChartQuote]?
    }

    private struct ChartQuote: Decodable {
        let close: [Double?]?
    }
}
