// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Settings › Steam › Download server (download-region-picker).
///
/// Madeira's own Steam downloader asks Steam's content directory
/// (IContentServerDirectoryService/GetServersForSteamPipe) for servers near a
/// "cell id". Steam normally picks the cell from the sign-in. This lets the
/// person pick a region instead; Automatic keeps Steam's choice.
///
/// The choice is stored in the same key DepotDownloader.contentServers already
/// reads, env.MADEIRA_STEAM_CELL_ID in madeira.cfg, so no download code changes.
/// Cell ids are Valve's own; the full list below is Steam app 7's
/// `client_cell_list` (the regions Valve's client offers). Off switch:
/// env.MADEIRA_DOWNLOAD_REGION_PICKER = 0 hides the row (a cell id already in
/// madeira.cfg keeps working either way).
enum SteamDownloadRegion {
    struct Region { let cell: UInt32; let name: String }

    static let key = "env.MADEIRA_STEAM_CELL_ID"

    /// Cell ids from Steam app 7's `client_cell_list`, sorted by region key.
    static let all: [Region] = [
        Region(cell: 116, name: "AR - Buenos Aires"),
        Region(cell: 92, name: "AT - Vienna"),
        Region(cell: 54, name: "AU - Adelaide"),
        Region(cell: 51, name: "AU - Brisbane"),
        Region(cell: 53, name: "AU - Melbourne"),
        Region(cell: 55, name: "AU - Perth"),
        Region(cell: 52, name: "AU - Sydney"),
        Region(cell: 224, name: "BR - Belem"),
        Region(cell: 220, name: "BR - Belo Horizonte"),
        Region(cell: 154, name: "BR - Brasilia"),
        Region(cell: 222, name: "BR - Campo Grande"),
        Region(cell: 219, name: "BR - Cuiaba"),
        Region(cell: 221, name: "BR - Curitiba"),
        Region(cell: 223, name: "BR - Manaus"),
        Region(cell: 156, name: "BR - Porto Alegre"),
        Region(cell: 153, name: "BR - Recife"),
        Region(cell: 155, name: "BR - Rio"),
        Region(cell: 225, name: "BR - Salvador"),
        Region(cell: 25, name: "BR - São Paulo"),
        Region(cell: 134, name: "CA - Calgary"),
        Region(cell: 133, name: "CA - Edmonton"),
        Region(cell: 81, name: "CA - Montreal"),
        Region(cell: 136, name: "CA - Ottawa"),
        Region(cell: 20, name: "CA - Toronto"),
        Region(cell: 94, name: "CA - Vancouver"),
        Region(cell: 135, name: "CA - Winnipeg"),
        Region(cell: 117, name: "CL - Santiago"),
        Region(cell: 46, name: "CN - Beijing"),
        Region(cell: 171, name: "CN - Changsha"),
        Region(cell: 48, name: "CN - Chengdu"),
        Region(cell: 204, name: "CN - Chongqing"),
        Region(cell: 206, name: "CN - Dalian"),
        Region(cell: 202, name: "CN - Dongguan"),
        Region(cell: 148, name: "CN - Guangzhou"),
        Region(cell: 198, name: "CN - Hangzhou"),
        Region(cell: 166, name: "CN - Harbin"),
        Region(cell: 33, name: "CN - Hong Kong"),
        Region(cell: 167, name: "CN - Kunming"),
        Region(cell: 200, name: "CN - Nanjing"),
        Region(cell: 211, name: "CN - Nanning"),
        Region(cell: 199, name: "CN - Ningbo"),
        Region(cell: 168, name: "CN - Qingdao"),
        Region(cell: 47, name: "CN - Shanghai"),
        Region(cell: 205, name: "CN - Shenyang"),
        Region(cell: 201, name: "CN - Shenzhen"),
        Region(cell: 197, name: "CN - Suzhou"),
        Region(cell: 203, name: "CN - Tianjin"),
        Region(cell: 169, name: "CN - Urumqi"),
        Region(cell: 159, name: "CN - Wuhan"),
        Region(cell: 160, name: "CN - Xian"),
        Region(cell: 170, name: "CN - Zhengzhou"),
        Region(cell: 119, name: "CO - Bogota"),
        Region(cell: 42, name: "CZ - Prague"),
        Region(cell: 90, name: "DE - Berlin"),
        Region(cell: 87, name: "DE - Düsseldorf"),
        Region(cell: 5, name: "DE - Frankfurt"),
        Region(cell: 89, name: "DE - Hamburg"),
        Region(cell: 91, name: "DE - Munich"),
        Region(cell: 41, name: "DK - Copenhagen"),
        Region(cell: 125, name: "EG - Cairo"),
        Region(cell: 186, name: "ES - Barcelona"),
        Region(cell: 40, name: "ES - Madrid"),
        Region(cell: 188, name: "ES - Málaga"),
        Region(cell: 187, name: "ES - Valencia"),
        Region(cell: 68, name: "FI - Helsinki"),
        Region(cell: 96, name: "FR - Marseille"),
        Region(cell: 14, name: "FR - Paris"),
        Region(cell: 43, name: "GR - Athens"),
        Region(cell: 93, name: "HU - Budapest"),
        Region(cell: 69, name: "IE - Dublin"),
        Region(cell: 143, name: "IN - Bangalore"),
        Region(cell: 141, name: "IN - Chennai"),
        Region(cell: 142, name: "IN - Delhi"),
        Region(cell: 144, name: "IN - Hyderabad"),
        Region(cell: 44, name: "ID - Jakarta"),
        Region(cell: 145, name: "IN - Kolkata"),
        Region(cell: 36, name: "IN - Mumbai"),
        Region(cell: 184, name: "IT - Milan"),
        Region(cell: 37, name: "IT - Rome"),
        Region(cell: 181, name: "JP - Fukuoka"),
        Region(cell: 179, name: "JP - Nagoya"),
        Region(cell: 180, name: "JP - Osaka"),
        Region(cell: 177, name: "JP - Sapporo"),
        Region(cell: 178, name: "JP - Sendai"),
        Region(cell: 32, name: "JP - Tokyo"),
        Region(cell: 131, name: "KE - Nairobi"),
        Region(cell: 182, name: "KR - Busan"),
        Region(cell: 8, name: "KR - Seoul"),
        Region(cell: 217, name: "KZ - Almaty"),
        Region(cell: 218, name: "LV - Riga"),
        Region(cell: 132, name: "MA - Rabat"),
        Region(cell: 115, name: "MX - Mexico City"),
        Region(cell: 72, name: "MY - Kuala Lumpur"),
        Region(cell: 130, name: "NG - Lagos"),
        Region(cell: 15, name: "NL - Amsterdam"),
        Region(cell: 67, name: "NO - Oslo"),
        Region(cell: 22, name: "NZ - Auckland"),
        Region(cell: 118, name: "PE - Lima"),
        Region(cell: 210, name: "PH - Baguio"),
        Region(cell: 208, name: "PH - Cebu"),
        Region(cell: 209, name: "PH - Davao"),
        Region(cell: 45, name: "PH - Manila"),
        Region(cell: 128, name: "PK - Karachi"),
        Region(cell: 183, name: "PL - Katowice"),
        Region(cell: 38, name: "PL - Warsaw"),
        Region(cell: 16, name: "RO - Bucharest"),
        Region(cell: 157, name: "RU - Irkutsk"),
        Region(cell: 151, name: "RU - Kazan"),
        Region(cell: 7, name: "RU - Moscow"),
        Region(cell: 62, name: "RU - Novosibirsk"),
        Region(cell: 150, name: "RU - Rostov"),
        Region(cell: 149, name: "RU - St. Petersburg"),
        Region(cell: 152, name: "RU - Vladivostok"),
        Region(cell: 39, name: "RU - Yekaterinburg"),
        Region(cell: 126, name: "SA - Riyadh"),
        Region(cell: 176, name: "SE - Göteborg"),
        Region(cell: 175, name: "SE - Malmö"),
        Region(cell: 66, name: "SE - Stockholm"),
        Region(cell: 34, name: "TH - Bangkok"),
        Region(cell: 189, name: "TR - Ankara"),
        Region(cell: 124, name: "TR - Istanbul"),
        Region(cell: 190, name: "TR - Izmir"),
        Region(cell: 9, name: "TW - Taiwan"),
        Region(cell: 127, name: "AE - Dubai"),
        Region(cell: 193, name: "UA - Kharkiv"),
        Region(cell: 73, name: "UA - Kiev"),
        Region(cell: 192, name: "UA - Lviv"),
        Region(cell: 191, name: "UA - Odessa"),
        Region(cell: 216, name: "UA - Sevastopol"),
        Region(cell: 4, name: "UK - London"),
        Region(cell: 85, name: "UK - Manchester"),
        Region(cell: 147, name: "US - Anchorage"),
        Region(cell: 50, name: "US - Atlanta"),
        Region(cell: 207, name: "US - Austin"),
        Region(cell: 82, name: "US - Boston"),
        Region(cell: 84, name: "US - Charlotte"),
        Region(cell: 1, name: "US - Chicago"),
        Region(cell: 95, name: "US - Columbus"),
        Region(cell: 65, name: "US - Dallas"),
        Region(cell: 63, name: "US - Washington, DC"),
        Region(cell: 49, name: "US - Denver"),
        Region(cell: 79, name: "US - Detroit"),
        Region(cell: 146, name: "US - Honolulu"),
        Region(cell: 78, name: "US - Houston"),
        Region(cell: 64, name: "US - Los Angeles"),
        Region(cell: 12, name: "US - Miami"),
        Region(cell: 76, name: "US - Minneapolis"),
        Region(cell: 2, name: "US - New York"),
        Region(cell: 83, name: "US - Philadelphia"),
        Region(cell: 11, name: "US - Phoenix"),
        Region(cell: 80, name: "US - Pittsburgh"),
        Region(cell: 75, name: "US - Sacramento"),
        Region(cell: 74, name: "US - San Diego"),
        Region(cell: 10, name: "US - San Jose"),
        Region(cell: 31, name: "US - Seattle"),
        Region(cell: 77, name: "US - St. Louis"),
        Region(cell: 97, name: "ZA - Capetown"),
        Region(cell: 26, name: "ZA - Johannesburg"),
        Region(cell: 165, name: "Belarus"),
        Region(cell: 86, name: "Belgium"),
        Region(cell: 164, name: "Bolivia"),
        Region(cell: 194, name: "Bulgaria"),
        Region(cell: 70, name: "Cambodia"),
        Region(cell: 212, name: "Canary Islands"),
        Region(cell: 172, name: "Caucasus"),
        Region(cell: 173, name: "Central Asia"),
        Region(cell: 195, name: "Croatia"),
        Region(cell: 163, name: "Ecuador"),
        Region(cell: 226, name: "Guam"),
        Region(cell: 29, name: "Iceland"),
        Region(cell: 30, name: "Israel"),
        Region(cell: 158, name: "Kazakhstan"),
        Region(cell: 215, name: "Kuwait"),
        Region(cell: 196, name: "Lithuania"),
        Region(cell: 129, name: "Luxembourg"),
        Region(cell: 213, name: "Mauritius"),
        Region(cell: 161, name: "Mongolia"),
        Region(cell: 174, name: "Pacific Islands"),
        Region(cell: 139, name: "Panama"),
        Region(cell: 185, name: "Portugal"),
        Region(cell: 140, name: "Puerto Rico"),
        Region(cell: 214, name: "Reunion"),
        Region(cell: 35, name: "Singapore"),
        Region(cell: 88, name: "Switzerland"),
        Region(cell: 162, name: "Venezuela"),
        Region(cell: 71, name: "Vietnam"),
    ]

    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_DOWNLOAD_REGION_PICKER") }

    /// The cell id in madeira.cfg, or 0 for Automatic.
    static var chosen: UInt32 {
        guard let raw = MadeiraConfig.get(key), let v = UInt32(raw.trimmingCharacters(in: .whitespaces)) else { return 0 }
        return v
    }

    static func choose(_ cell: UInt32) {
        MadeiraConfig.set(key, cell == 0 ? nil : String(cell))
        SteamLog.event("[steam-cdn] download region set to \(cell == 0 ? "Automatic" : (all.first { $0.cell == cell }?.name ?? "cell \(cell)")) (cell \(cell))")
    }

    /// Picker values: 0 (Automatic), every known cell, and a cell already in madeira.cfg that is not on the list.
    static func choices(including current: UInt32) -> [UInt32] {
        var out: [UInt32] = [0] + all.map { $0.cell }
        if current != 0, !out.contains(current) { out.append(current) }
        return out
    }

    static func title(_ cell: UInt32) -> String {
        if cell == 0 { return "Automatic" }
        return all.first { $0.cell == cell }?.name ?? "Custom (cell \(cell))"
    }
}
