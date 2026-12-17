import Foundation

struct LibraryEntity: Codable, Equatable {
    var images: [VMImageEntity] = []
    var states: [VMStateEntity] = []
}
