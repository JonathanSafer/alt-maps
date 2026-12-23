import CoreLocation
import MapLibre
import SwiftUI
import UIKit

struct MapCameraState: Equatable {
    var center: CLLocationCoordinate2D
    var distance: Double
    var heading: Double
    var pitch: Double

    static func == (lhs: MapCameraState, rhs: MapCameraState) -> Bool {
        lhs.center.latitude == rhs.center.latitude
            && lhs.center.longitude == rhs.center.longitude
            && lhs.distance == rhs.distance
            && lhs.heading == rhs.heading
            && lhs.pitch == rhs.pitch
    }
}

struct ProtomapsMapView: UIViewRepresentable {
    var styleURL: URL?
    var camera: MapCameraState
    var dish: CLLocationCoordinate2D?
    var accuracyM: Double?
    var arrowHeading: Double?
    var onCameraChange: (MapCameraState, Double, Bool) -> Void
    var onUserPan: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCameraChange: onCameraChange, onUserPan: onUserPan)
    }

    func makeUIView(context: Context) -> MLNMapView {
        let mapView = MLNMapView(frame: .zero, styleURL: styleURL)
        mapView.delegate = context.coordinator
        mapView.showsCompassView = true
        mapView.showsScale = true
        mapView.compassViewPosition = .topRight
        mapView.scaleBarPosition = .bottomLeft
        mapView.scaleBarMargins = CGPoint(x: 12, y: 168)
        mapView.logoView.isHidden = true
        mapView.attributionButtonPosition = .bottomRight
        mapView.attributionButtonMargins = CGPoint(x: 12, y: 168)
        mapView.prefetchesTiles = true
        context.coordinator.mapView = mapView
        applyCamera(camera, to: mapView, animated: false)
        return mapView
    }

    func updateUIView(_ mapView: MLNMapView, context: Context) {
        context.coordinator.onCameraChange = onCameraChange
        context.coordinator.onUserPan = onUserPan
        if mapView.styleURL != styleURL {
            mapView.styleURL = styleURL
        }
        context.coordinator.syncDish(on: mapView, coordinate: dish, accuracyM: accuracyM, arrowHeading: arrowHeading)
        if !context.coordinator.userInteracting {
            applyCamera(camera, to: mapView, animated: false)
        }
    }

    private func applyCamera(_ camera: MapCameraState, to mapView: MLNMapView, animated: Bool) {
        let next = MLNMapCamera(
            lookingAtCenter: camera.center,
            fromDistance: camera.distance,
            pitch: camera.pitch,
            heading: camera.heading
        )
        mapView.setCamera(next, animated: animated)
    }

    final class Coordinator: NSObject, MLNMapViewDelegate, UIGestureRecognizerDelegate {
        var onCameraChange: (MapCameraState, Double, Bool) -> Void
        var onUserPan: () -> Void
        weak var mapView: MLNMapView?
        var userInteracting = false
        private var dishAnnotation: MLNPointAnnotation?
        private var accuracyOverlay: MLNPolygon?
        private var arrowHeading: Double?
        private var lastAccuracy: Double?
        private var panRecognizer: UIPanGestureRecognizer?

        init(onCameraChange: @escaping (MapCameraState, Double, Bool) -> Void, onUserPan: @escaping () -> Void) {
            self.onCameraChange = onCameraChange
            self.onUserPan = onUserPan
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            if panRecognizer == nil {
                let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
                pan.delegate = self
                pan.cancelsTouchesInView = false
                mapView.addGestureRecognizer(pan)
                panRecognizer = pan
            }
            syncDish(on: mapView, coordinate: dishAnnotation?.coordinate, accuracyM: lastAccuracy, arrowHeading: arrowHeading)
        }

        func mapView(_ mapView: MLNMapView, regionIsChangingWith reason: MLNCameraChangeReason) {
            report(mapView, user: isUserReason(reason))
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            userInteracting = false
            report(mapView, user: isUserReason(reason))
        }

        func mapView(_ mapView: MLNMapView, fillColorForPolygonAnnotation annotation: MLNPolygon) -> UIColor {
            UIColor.tintColor.withAlphaComponent(0.12)
        }

        func mapView(_ mapView: MLNMapView, strokeColorForShapeAnnotation annotation: MLNShape) -> UIColor {
            UIColor.tintColor.withAlphaComponent(0.7)
        }

        func mapView(_ mapView: MLNMapView, alphaForShapeAnnotation annotation: MLNShape) -> CGFloat {
            1
        }

        func mapView(_ mapView: MLNMapView, lineWidthForPolylineAnnotation annotation: MLNPolyline) -> CGFloat {
            1
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            guard annotation is MLNPointAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "dish") ?? DishAnnotationView(reuseIdentifier: "dish")
            (view as? DishAnnotationView)?.headingDeg = arrowHeading
            return view
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began || gesture.state == .changed {
                userInteracting = true
                onUserPan()
            }
        }

        func syncDish(on mapView: MLNMapView, coordinate: CLLocationCoordinate2D?, accuracyM: Double?, arrowHeading: Double?) {
            self.arrowHeading = arrowHeading
            self.lastAccuracy = accuracyM
            if let coordinate {
                if let dishAnnotation {
                    dishAnnotation.coordinate = coordinate
                } else {
                    let annotation = MLNPointAnnotation()
                    annotation.coordinate = coordinate
                    mapView.addAnnotation(annotation)
                    dishAnnotation = annotation
                }
                if let view = mapView.view(for: dishAnnotation!) as? DishAnnotationView {
                    view.headingDeg = arrowHeading
                }
            } else if let dishAnnotation {
                mapView.removeAnnotation(dishAnnotation)
                self.dishAnnotation = nil
            }

            if let accuracyOverlay {
                mapView.removeOverlay(accuracyOverlay)
                self.accuracyOverlay = nil
            }
            if let coordinate, let accuracyM, accuracyM > 0 {
                var coords = circleCoordinates(center: coordinate, radius: accuracyM)
                let circle = MLNPolygon(coordinates: &coords, count: UInt(coords.count))
                mapView.addOverlay(circle)
                accuracyOverlay = circle
            }
        }

        private func report(_ mapView: MLNMapView, user: Bool) {
            let camera = mapView.camera
            let state = MapCameraState(
                center: camera.centerCoordinate,
                distance: camera.viewingDistance,
                heading: camera.heading,
                pitch: camera.pitch
            )
            let span = mapView.visibleCoordinateBounds.ne.latitude - mapView.visibleCoordinateBounds.sw.latitude
            onCameraChange(state, abs(span), user)
        }

        private func circleCoordinates(center: CLLocationCoordinate2D, radius: Double) -> [CLLocationCoordinate2D] {
            let vertices = 64
            let earth = 6_371_000.0
            let dist = radius / earth
            let lat1 = center.latitude * .pi / 180
            let lon1 = center.longitude * .pi / 180
            var coords: [CLLocationCoordinate2D] = []
            for i in 0...vertices {
                let bearing = Double(i) * 2 * .pi / Double(vertices)
                let lat2 = asin(sin(lat1) * cos(dist) + cos(lat1) * sin(dist) * cos(bearing))
                let lon2 = lon1 + atan2(sin(bearing) * sin(dist) * cos(lat1), cos(dist) - sin(lat1) * sin(lat2))
                coords.append(CLLocationCoordinate2D(latitude: lat2 * 180 / .pi, longitude: lon2 * 180 / .pi))
            }
            return coords
        }

        private func isUserReason(_ reason: MLNCameraChangeReason) -> Bool {
            reason.contains(.gesturePan)
                || reason.contains(.gesturePinch)
                || reason.contains(.gestureRotate)
                || reason.contains(.gestureZoomIn)
                || reason.contains(.gestureZoomOut)
                || reason.contains(.gestureOneFingerZoom)
                || reason.contains(.gestureTilt)
        }
    }
}

private final class DishAnnotationView: MLNAnnotationView {
    var headingDeg: Double? {
        didSet { arrow.transform = CGAffineTransform(rotationAngle: CGFloat((headingDeg ?? 0) * .pi / 180)) }
    }

    private let halo = UIView()
    private let arrow = UIImageView()

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        bounds = CGRect(x: 0, y: 0, width: 34, height: 34)
        halo.frame = bounds
        halo.backgroundColor = UIColor.tintColor.withAlphaComponent(0.22)
        halo.layer.cornerRadius = 17
        addSubview(halo)
        let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .bold)
        arrow.image = UIImage(systemName: "location.north.fill", withConfiguration: config)
        arrow.tintColor = .tintColor
        arrow.contentMode = .scaleAspectFit
        arrow.frame = bounds.insetBy(dx: 6, dy: 6)
        addSubview(arrow)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
