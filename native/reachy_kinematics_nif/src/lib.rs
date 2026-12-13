//! Stewart Platform Kinematics for Reachy Mini Robot
//!
//! This library provides inverse and forward kinematics for the Stewart Platform
//! mechanism used in the Reachy Mini robot head.
//!
//! ## Bindings
//!
//! - `pyo3-bindings` (default): Python bindings via PyO3
//! - `rustler-bindings`: Elixir/Erlang bindings via Rustler

use nalgebra::{DVector, Matrix3, Matrix3x6, Matrix4, MatrixXx6, Vector3};
use serde::Deserialize;

// ============================================================================
// Constants
// ============================================================================

/// Z offset from robot base to head platform neutral position (meters)
pub const HEAD_Z_OFFSET: f64 = 0.177;

/// Motor arm length (meters) - from motor shaft to rod attachment
pub const MOTOR_ARM_LENGTH: f64 = 0.038;

/// Rod length (meters) - connecting motor arm to platform
pub const ROD_LENGTH: f64 = 0.09;

// ============================================================================
// Core Kinematics (public API)
// ============================================================================

/// Branch (leg) configuration for one Stewart platform actuator
pub struct Branch {
    pub branch_platform: Vector3<f64>,
    pub t_world_motor: Matrix4<f64>,
    pub solution: f64,
    jacobian: Matrix3x6<f64>,
}

/// Stewart Platform Kinematics Engine
///
/// Provides inverse and forward kinematics for the 6-DOF Stewart platform.
/// Initialize with motor geometry, add 6 branches, then use IK/FK functions.
#[allow(dead_code)]
pub struct Kinematics {
    motor_arm_length: f64,
    rod_length: f64,
    t_world_platform: Matrix4<f64>,
    line_search_maximum_iterations: usize,
    branches: Vec<Branch>,
    body_yaw: f64,
}

impl Kinematics {
    /// Create new kinematics engine with motor geometry
    pub fn new(motor_arm_length: f64, rod_length: f64) -> Self {
        let t_world_platform = Matrix4::identity();
        let line_search_maximum_iterations = 16;

        let branches = Vec::new();
        Self {
            motor_arm_length,
            rod_length,
            t_world_platform,
            line_search_maximum_iterations,
            branches,
            body_yaw: 0.0,
        }
    }

    /// Add a branch (leg) configuration
    ///
    /// # Arguments
    /// * `branch_platform` - Attachment point on platform in platform frame
    /// * `t_world_motor` - Transform from world to motor frame
    /// * `solution` - Parity: +1 or -1 for IK solution selection
    pub fn add_branch(
        &mut self,
        branch_platform: Vector3<f64>,
        t_world_motor: Matrix4<f64>,
        solution: f64,
    ) {
        // Building a 3x6 jacobian relating platform velocity to branch anchor point
        // linear velocity Linear velocity is kept as identity and angular velocity is
        // using Varignon's formula w x p, which Is anti-symmetric -p x w and used in
        // matrix form [-p]

        let mut jacobian: Matrix3x6<f64> = Matrix3x6::zeros();
        let mut slice = jacobian.view_mut((0, 0), (3, 3));
        slice += Matrix3::identity();
        let p = -branch_platform;
        let mut slice = jacobian.view_mut((0, 3), (3, 3));
        slice[(0, 1)] = -p.z;
        slice[(0, 2)] = p.y;
        slice[(1, 0)] = p.z;
        slice[(1, 2)] = -p.x;
        slice[(2, 0)] = -p.y;
        slice[(2, 1)] = p.x;

        self.branches.push(Branch {
            branch_platform,
            t_world_motor,
            solution,
            jacobian,
        });
    }

    fn wrap_angle(angle: f64) -> f64 {
        angle
            - (2.0 * std::f64::consts::PI)
                * ((angle + std::f64::consts::PI) * (1.0 / (2.0 * std::f64::consts::PI))).floor()
    }

    /// Safe inverse kinematics with body yaw constraints
    ///
    /// Returns [body_yaw, s1, s2, s3, s4, s5, s6] - 7 values total
    pub fn inverse_kinematics_safe(
        &mut self,
        t_world_platform: Matrix4<f64>,
        body_yaw: Option<f64>,
        max_relative_yaw: Option<f64>,
        max_body_yaw: Option<f64>,
    ) -> Vec<f64> {
        let mut joint_angles: Vec<f64> = vec![0.0; self.branches.len() + 1];
        let mut body_yaw_target = 0.0;
        // if body yaw is specified, rotate the platform accordingly
        if body_yaw.is_some() {
            body_yaw_target = -body_yaw.unwrap();
            // first verify if the body yaw is within the allowed limits
            // relative yaw is the yaw difference between the current platform yaw and body yaw
            // it should stays within +/- max_relative_yaw
            if let Some(max_rel_yaw) = max_relative_yaw {
                let current_yaw = t_world_platform[(0, 1)].atan2(t_world_platform[(0, 0)]);
                let relative_yaw = body_yaw_target - current_yaw;
                body_yaw_target = current_yaw + relative_yaw.clamp(-max_rel_yaw, max_rel_yaw);
            }
            // then clamp the body yaw within +/- max_body_yaw
            // this is physically limited by the mechanical design
            if let Some(max_body_yaw) = max_body_yaw {
                body_yaw_target = body_yaw_target.clamp(-max_body_yaw, max_body_yaw);
            }
            body_yaw_target = -body_yaw_target;
        }

        // construct the joint angles vector
        joint_angles[0] = body_yaw_target;
        joint_angles[1..]
            .copy_from_slice(&self.inverse_kinematics(t_world_platform, Some(body_yaw_target)));
        joint_angles
    }

    /// Inverse kinematics: platform pose -> joint angles
    ///
    /// # Arguments
    /// * `t_world_platform` - 4x4 homogeneous transform of platform in world frame
    /// * `body_yaw` - Optional body yaw rotation (radians)
    ///
    /// # Returns
    /// Vector of 6 joint angles in radians
    #[allow(non_snake_case)]
    pub fn inverse_kinematics(
        &mut self,
        t_world_platform: Matrix4<f64>,
        body_yaw: Option<f64>,
    ) -> Vec<f64> {
        let mut joint_angles: Vec<f64> = vec![0.0; self.branches.len()];
        let rs = self.motor_arm_length;
        let rp = self.rod_length;

        let mut t_world_platform_target = t_world_platform;

        // if body yaw is specified, rotate the platform accordingly
        if body_yaw.is_some() {
            let yaw = body_yaw.unwrap();
            let rotation = nalgebra::Rotation3::from_axis_angle(
                &nalgebra::Unit::new_normalize(Vector3::z()),
                -yaw,
            );
            let t_yaw = rotation.to_homogeneous();
            t_world_platform_target = t_yaw * t_world_platform;
        }

        for (k, branch) in self.branches.iter().enumerate() {
            let t_world_motor_inv = branch.t_world_motor.try_inverse().unwrap();
            let branch_motor = t_world_motor_inv
                * t_world_platform_target
                * Matrix4::new(
                    1.0,
                    0.0,
                    0.0,
                    branch.branch_platform.x,
                    0.0,
                    1.0,
                    0.0,
                    branch.branch_platform.y,
                    0.0,
                    0.0,
                    1.0,
                    branch.branch_platform.z,
                    0.0,
                    0.0,
                    0.0,
                    1.0,
                );
            let px = branch_motor[(0, 3)];
            let py = branch_motor[(1, 3)];
            let pz = branch_motor[(2, 3)];

            let x = px.powi(2) + 2.0 * px * rs + py.powi(2) + pz.powi(2) - rp.powi(2) + rs.powi(2);
            let y = 2.0 * py * rs
                + branch.solution
                    * (-(px.powi(4))
                        - 2.0 * px.powi(2) * py.powi(2)
                        - 2.0 * px.powi(2) * pz.powi(2)
                        + 2.0 * px.powi(2) * rp.powi(2)
                        + 2.0 * px.powi(2) * rs.powi(2)
                        - py.powi(4)
                        - 2.0 * py.powi(2) * pz.powi(2)
                        + 2.0 * py.powi(2) * rp.powi(2)
                        + 2.0 * py.powi(2) * rs.powi(2)
                        - pz.powi(4)
                        + 2.0 * pz.powi(2) * rp.powi(2)
                        - 2.0 * pz.powi(2) * rs.powi(2)
                        - rp.powi(4)
                        + 2.0 * rp.powi(2) * rs.powi(2)
                        - rs.powi(4))
                    .sqrt();

            joint_angles[k] = Self::wrap_angle(2.0 * y.atan2(x));
        }
        joint_angles
    }

    /// Reset forward kinematics initial pose guess
    pub fn reset_forward_kinematics(&mut self, t_world_platform: Matrix4<f64>) {
        self.t_world_platform = t_world_platform;
    }

    /// Forward kinematics: joint angles -> platform pose
    ///
    /// Uses iterative line-search to solve FK from 6 joint angles.
    ///
    /// # Arguments
    /// * `joint_angles` - Vector of 6 joint angles in radians
    /// * `body_yaw` - Optional body yaw rotation (radians)
    ///
    /// # Returns
    /// 4x4 homogeneous transform of platform in world frame
    #[allow(non_snake_case)]
    pub fn forward_kinematics(
        &mut self,
        joint_angles: Vec<f64>,
        body_yaw: Option<f64>,
    ) -> Matrix4<f64> {
        if self.branches.len() != 6 {
            panic!("Forward kinematics requires exactly 6 joint angles");
        }

        let mut J = MatrixXx6::<f64>::zeros(6);
        let mut errors = DVector::<f64>::zeros(6);
        let mut arms_motor: Vec<Vector3<f64>> = Vec::new();

        for k in 0..self.branches.len() {
            let branch = &self.branches[k];

            // Computing the position of motor arm in the motor frame
            let arm_motor = self.motor_arm_length
                * Vector3::new(joint_angles[k].cos(), joint_angles[k].sin(), 0.0);
            arms_motor.push(arm_motor);

            // Expressing the tip of motor arm in the platform frame
            // Convert arm_motor to homogeneous coordinates for multiplication
            let arm_motor_hom = arm_motor.push(1.0);
            let arm_platform_hom =
                self.t_world_platform.try_inverse().unwrap() * branch.t_world_motor * arm_motor_hom;
            let arm_platform = arm_platform_hom.fixed_rows::<3>(0).into_owned();

            // Computing the current distance
            let current_distance = (arm_platform - branch.branch_platform).norm();

            // Computing the arm-to-branch vector in platform frame
            let arm_branch_platform: Vector3<f64> = branch.branch_platform - arm_platform;

            // Computing the jacobian of the distance
            let mut slice = J.view_mut((k, 0), (1, 6));
            slice += arm_branch_platform.transpose() * branch.jacobian;
            errors[k] = self.rod_length - current_distance;
        }

        // If the error is sufficiently high, performs a line-search along the direction given by the jacobian inverse
        if errors.norm() > 1e-6 {
            let mut V = J.pseudo_inverse(1e-6).unwrap() * errors.clone();
            for _i in 0..self.line_search_maximum_iterations {
                let mut T: Matrix4<f64> = Matrix4::identity();
                T[(0, 3)] = V[0];
                T[(1, 3)] = V[1];
                T[(2, 3)] = V[2];

                let norm = V.fixed_rows::<3>(3).norm();
                if norm.abs() > 1e-6 {
                    let tail = V.fixed_rows::<3>(3).normalize();
                    let axis = nalgebra::Unit::new_normalize(tail);
                    let rotation = nalgebra::Rotation3::from_axis_angle(&axis, norm);
                    let linear = rotation.matrix();
                    let mut slice = T.view_mut((0, 0), (3, 3));
                    slice.copy_from(linear);
                }
                let t_world_platform2 = self.t_world_platform * T;

                let mut new_errors = DVector::<f64>::zeros(self.branches.len());
                for k in 0..self.branches.len() {
                    let branch = &self.branches[k];

                    let arm_motor_hom = arms_motor[k].push(1.0);
                    let arm_platform_hom = t_world_platform2.try_inverse().unwrap()
                        * branch.t_world_motor
                        * arm_motor_hom;
                    let arm_platform = arm_platform_hom.fixed_rows::<3>(0).into_owned();
                    let current_distance = (arm_platform - branch.branch_platform).norm();

                    new_errors[k] = self.rod_length - current_distance;
                }

                if new_errors.norm() < errors.norm() {
                    self.t_world_platform = t_world_platform2;
                    break;
                } else {
                    for j in 0..V.len() {
                        V[j] *= 0.5;
                    }
                }
            }
        }

        // prepare the return value by applying body yaw if specified
        let mut t_world_platform = self.t_world_platform;

        // rotate the body around Z if body_yaw is specified
        if let Some(yaw) = body_yaw {
            // remove the z offset
            t_world_platform[(2, 3)] -= HEAD_Z_OFFSET;
            // rotate
            let rotation = nalgebra::Rotation3::from_axis_angle(
                &nalgebra::Unit::new_normalize(Vector3::z()),
                yaw,
            );
            let t_yaw = rotation.to_homogeneous();
            t_world_platform = t_yaw * t_world_platform;
            // re-apply the z offset
            t_world_platform[(2, 3)] += HEAD_Z_OFFSET;
        }

        t_world_platform
    }
}

// ============================================================================
// Motor configuration from motors.json
// ============================================================================

#[allow(non_snake_case)]
/// Motor configuration from kinematics_data.json
#[derive(Deserialize)]
pub struct MotorConfig {
    pub branch_position: [f64; 3],
    #[serde(rename = "T_motor_world")]
    pub t_motor_world: [[f64; 4]; 4],
    pub solution: f64,
}

/// Full kinematics data structure (matches Python SDK's kinematics_data.json)
#[derive(Deserialize)]
pub struct KinematicsData {
    pub motor_arm_length: f64,
    pub rod_length: f64,
    pub head_z_offset: f64,
    pub motors: Vec<MotorConfig>,
}

/// Legacy motors-only array format (for backwards compatibility)
#[derive(Deserialize)]
#[serde(untagged)]
enum KinematicsJsonFormat {
    Full(KinematicsData),
    MotorsOnly(Vec<MotorConfig>),
}

/// Initialize kinematics from JSON content
/// Supports both full format (kinematics_data.json) and legacy motors-only format
pub fn init_from_motors_json(json: &str) -> Result<Kinematics, String> {
    let parsed: KinematicsJsonFormat =
        serde_json::from_str(json).map_err(|e| format!("JSON parse error: {}", e))?;

    let (motor_arm, rod_len, head_z, motors) = match parsed {
        KinematicsJsonFormat::Full(data) => {
            (data.motor_arm_length, data.rod_length, data.head_z_offset, data.motors)
        }
        KinematicsJsonFormat::MotorsOnly(motors) => {
            // Fall back to hardcoded values for legacy format
            (MOTOR_ARM_LENGTH, ROD_LENGTH, HEAD_Z_OFFSET, motors)
        }
    };

    if motors.len() != 6 || ![motor_arm, rod_len, head_z].iter().all(|n| n.is_finite() && *n > 0.0) {
        return Err("Expected six motors and positive finite geometry".into());
    }
    let mut kin = Kinematics::new(motor_arm, rod_len);

    for motor in motors {
        let branch_position = Vector3::new(
            motor.branch_position[0],
            motor.branch_position[1],
            motor.branch_position[2],
        );

        let t_motor_world = Matrix4::new(
            motor.t_motor_world[0][0],
            motor.t_motor_world[0][1],
            motor.t_motor_world[0][2],
            motor.t_motor_world[0][3],
            motor.t_motor_world[1][0],
            motor.t_motor_world[1][1],
            motor.t_motor_world[1][2],
            motor.t_motor_world[1][3],
            motor.t_motor_world[2][0],
            motor.t_motor_world[2][1],
            motor.t_motor_world[2][2],
            motor.t_motor_world[2][3],
            motor.t_motor_world[3][0],
            motor.t_motor_world[3][1],
            motor.t_motor_world[3][2],
            motor.t_motor_world[3][3],
        );

        // Convert solution: 0 -> -1, 1 -> +1
        let solution = if motor.solution != 0.0 { 1.0 } else { -1.0 };

        // Invert the matrix as upstream does
        kin.add_branch(
            branch_position,
            t_motor_world.try_inverse().ok_or("Singular motor transform")?,
            solution,
        );
    }

    // Set initial pose at neutral position (use parsed head_z if available)
    let t_world_platform =
        nalgebra::Matrix4::new_translation(&nalgebra::Vector3::new(0.0, 0.0, head_z));
    kin.reset_forward_kinematics(t_world_platform);

    Ok(kin)
}

// ============================================================================
// Python bindings (pyo3)
// ============================================================================

#[cfg(feature = "pyo3-bindings")]
mod pyo3_bindings {
    use super::*;
    use pyo3::prelude::*;
    use pyo3_stub_gen::{
        define_stub_info_gatherer,
        derive::{gen_stub_pyclass, gen_stub_pymethods},
    };

    #[gen_stub_pyclass]
    #[pyclass(frozen)]
    pub struct ReachyMiniRustKinematics {
        inner: std::sync::Mutex<Kinematics>,
    }

    #[gen_stub_pymethods]
    #[pymethods]
    impl ReachyMiniRustKinematics {
        #[new]
        fn new(motor_arm_length: f64, rod_length: f64) -> Self {
            Self {
                inner: std::sync::Mutex::new(Kinematics::new(motor_arm_length, rod_length)),
            }
        }

        fn add_branch(
            &self,
            branch_platform: [f64; 3],
            t_world_motor: [[f64; 4]; 4],
            solution: f64,
        ) {
            let branch_platform: Vector3<f64> =
                Vector3::new(branch_platform[0], branch_platform[1], branch_platform[2]);

            let t_world_motor: Matrix4<f64> = Matrix4::new(
                t_world_motor[0][0],
                t_world_motor[0][1],
                t_world_motor[0][2],
                t_world_motor[0][3],
                t_world_motor[1][0],
                t_world_motor[1][1],
                t_world_motor[1][2],
                t_world_motor[1][3],
                t_world_motor[2][0],
                t_world_motor[2][1],
                t_world_motor[2][2],
                t_world_motor[2][3],
                t_world_motor[3][0],
                t_world_motor[3][1],
                t_world_motor[3][2],
                t_world_motor[3][3],
            );
            self.inner
                .lock()
                .unwrap()
                .add_branch(branch_platform, t_world_motor, solution);
        }

        #[pyo3(signature = (t_world_platform, body_yaw=None))]
        fn inverse_kinematics(
            &self,
            t_world_platform: [[f64; 4]; 4],
            body_yaw: Option<f64>,
        ) -> Vec<f64> {
            let t_world_platform = Matrix4::new(
                t_world_platform[0][0],
                t_world_platform[0][1],
                t_world_platform[0][2],
                t_world_platform[0][3],
                t_world_platform[1][0],
                t_world_platform[1][1],
                t_world_platform[1][2],
                t_world_platform[1][3],
                t_world_platform[2][0],
                t_world_platform[2][1],
                t_world_platform[2][2],
                t_world_platform[2][3],
                t_world_platform[3][0],
                t_world_platform[3][1],
                t_world_platform[3][2],
                t_world_platform[3][3],
            );
            self.inner
                .lock()
                .unwrap()
                .inverse_kinematics(t_world_platform, body_yaw)
        }

        fn reset_forward_kinematics(&self, t_world_platform: [[f64; 4]; 4]) {
            let t_world_platform = Matrix4::new(
                t_world_platform[0][0],
                t_world_platform[0][1],
                t_world_platform[0][2],
                t_world_platform[0][3],
                t_world_platform[1][0],
                t_world_platform[1][1],
                t_world_platform[1][2],
                t_world_platform[1][3],
                t_world_platform[2][0],
                t_world_platform[2][1],
                t_world_platform[2][2],
                t_world_platform[2][3],
                t_world_platform[3][0],
                t_world_platform[3][1],
                t_world_platform[3][2],
                t_world_platform[3][3],
            );
            self.inner
                .lock()
                .unwrap()
                .reset_forward_kinematics(t_world_platform);
        }

        #[pyo3(signature = (joint_angles, body_yaw=None))]
        fn forward_kinematics(
            &self,
            joint_angles: [f64; 6],
            body_yaw: Option<f64>,
        ) -> [[f64; 4]; 4] {
            let t = self
                .inner
                .lock()
                .unwrap()
                .forward_kinematics(joint_angles.to_vec(), body_yaw);
            [
                [t[(0, 0)], t[(0, 1)], t[(0, 2)], t[(0, 3)]],
                [t[(1, 0)], t[(1, 1)], t[(1, 2)], t[(1, 3)]],
                [t[(2, 0)], t[(2, 1)], t[(2, 2)], t[(2, 3)]],
                [t[(3, 0)], t[(3, 1)], t[(3, 2)], t[(3, 3)]],
            ]
        }

        #[pyo3(signature = (t_world_platform, body_yaw=None, max_relative_yaw=None, max_body_yaw=None))]
        fn inverse_kinematics_safe(
            &self,
            t_world_platform: [[f64; 4]; 4],
            body_yaw: Option<f64>,
            max_relative_yaw: Option<f64>,
            max_body_yaw: Option<f64>,
        ) -> Vec<f64> {
            let t_world_platform = Matrix4::new(
                t_world_platform[0][0],
                t_world_platform[0][1],
                t_world_platform[0][2],
                t_world_platform[0][3],
                t_world_platform[1][0],
                t_world_platform[1][1],
                t_world_platform[1][2],
                t_world_platform[1][3],
                t_world_platform[2][0],
                t_world_platform[2][1],
                t_world_platform[2][2],
                t_world_platform[2][3],
                t_world_platform[3][0],
                t_world_platform[3][1],
                t_world_platform[3][2],
                t_world_platform[3][3],
            );
            self.inner.lock().unwrap().inverse_kinematics_safe(
                t_world_platform,
                body_yaw,
                max_relative_yaw,
                max_body_yaw,
            )
        }
    }

    #[pyo3::pymodule]
    fn reachy_mini_rust_kinematics(m: &Bound<'_, PyModule>) -> PyResult<()> {
        m.add_class::<ReachyMiniRustKinematics>()?;
        Ok(())
    }

    define_stub_info_gatherer!(stub_info);
}

// ============================================================================
// Elixir bindings (Rustler)
// ============================================================================

#[cfg(feature = "rustler-bindings")]
mod rustler_bindings {
    use super::*;
    use once_cell::sync::Lazy;
    use rustler::{Env, Term};
    use std::sync::{Mutex, MutexGuard};

    // Global kinematics instance
    static KINEMATICS: Lazy<Mutex<Option<Kinematics>>> = Lazy::new(|| Mutex::new(None));

    fn lock_kinematics() -> Result<MutexGuard<'static, Option<Kinematics>>, String> {
        KINEMATICS
            .lock()
            .map_err(|_| "Kinematics mutex poisoned".to_string())
    }

    /// Initialize kinematics from motors.json content
    #[rustler::nif]
    fn reachy_init(motors_json: String) -> Result<bool, String> {
        let kin = init_from_motors_json(&motors_json)?;

        let mut guard = lock_kinematics()?;
        *guard = Some(kin);

        Ok(true)
    }

    /// Check if kinematics is initialized
    #[rustler::nif]
    fn reachy_is_initialized() -> bool {
        KINEMATICS
            .lock()
            .map(|guard| guard.is_some())
            .unwrap_or(false)
    }

    /// Inverse kinematics: 4x4 transform -> 6 joint angles
    #[rustler::nif]
    fn reachy_inverse_kinematics(
        transform: Vec<Vec<f64>>,
        body_yaw: Option<f64>,
    ) -> Result<Vec<f64>, String> {
        if let Some(yaw) = body_yaw {
            if !yaw.is_finite() {
                return Err("Invalid non-finite body_yaw".to_string());
            }
        }

        let t = try_matrix_from_nested(&transform)?;
        let mut guard = lock_kinematics()?;
        let kin = guard.as_mut().ok_or("Kinematics not initialized")?;

        let angles = kin.inverse_kinematics(t, body_yaw);
        validate_finite_angles(angles)
    }

    /// Safe inverse kinematics with body yaw constraints
    #[rustler::nif]
    fn reachy_inverse_kinematics_safe(
        transform: Vec<Vec<f64>>,
        body_yaw: Option<f64>,
        max_relative_yaw: Option<f64>,
        max_body_yaw: Option<f64>,
    ) -> Result<Vec<f64>, String> {
        for opt in [body_yaw, max_relative_yaw, max_body_yaw] {
            if let Some(v) = opt {
                if !v.is_finite() {
                    return Err("Invalid non-finite yaw constraint".to_string());
                }
            }
        }

        let t = try_matrix_from_nested(&transform)?;
        let mut guard = lock_kinematics()?;
        let kin = guard.as_mut().ok_or("Kinematics not initialized")?;

        let angles = kin.inverse_kinematics_safe(t, body_yaw, max_relative_yaw, max_body_yaw);
        validate_finite_angles(angles)
    }

    /// Forward kinematics: 6 joint angles -> 4x4 transform
    #[rustler::nif(schedule = "DirtyCpu")]
    fn reachy_forward_kinematics(
        joint_angles: Vec<f64>,
        body_yaw: Option<f64>,
    ) -> Result<Vec<Vec<f64>>, String> {
        if joint_angles.len() != 6 {
            return Err(format!(
                "Expected 6 Stewart joint angles, got {}",
                joint_angles.len()
            ));
        }

        if !joint_angles.iter().all(|a| a.is_finite()) {
            return Err("Invalid non-finite joint angle".to_string());
        }

        if let Some(yaw) = body_yaw {
            if !yaw.is_finite() {
                return Err("Invalid non-finite body_yaw".to_string());
            }
        }

        let mut guard = lock_kinematics()?;
        let kin = guard.as_mut().ok_or("Kinematics not initialized")?;

        // A single upstream FK call is one line-search step. Do not return an
        // intermediate pose or contaminate the next measurement on divergence.
        let previous = kin.t_world_platform;
        for _ in 0..32 {
            let t = kin.forward_kinematics(joint_angles.clone(), body_yaw);
            if !t.iter().all(|v| v.is_finite()) {
                break;
            }
            let check = kin.inverse_kinematics(t, body_yaw);
            if check.iter().zip(&joint_angles).all(|(a, b)| (a - b).abs() < 0.0002) {
                return Ok(matrix_to_nested(&t));
            }
        }
        kin.reset_forward_kinematics(previous);
        Err("Forward kinematics failed to converge".to_string())
    }

    /// Reset forward kinematics initial pose
    #[rustler::nif]
    fn reachy_reset_fk(transform: Vec<Vec<f64>>) -> Result<bool, String> {
        let t = try_matrix_from_nested(&transform)?;
        let mut guard = lock_kinematics()?;
        let kin = guard.as_mut().ok_or("Kinematics not initialized")?;

        if t.try_inverse().is_none() {
            return Err("Singular forward kinematics transform".into());
        }
        kin.reset_forward_kinematics(t);
        Ok(true)
    }

    /// Get geometry constants (from initialized kinematics or defaults)
    #[rustler::nif]
    fn reachy_get_geometry() -> (f64, f64, f64) {
        match KINEMATICS.lock() {
            Ok(guard) => match guard.as_ref() {
                Some(kin) => (kin.motor_arm_length, kin.rod_length, HEAD_Z_OFFSET),
                None => (MOTOR_ARM_LENGTH, ROD_LENGTH, HEAD_Z_OFFSET),
            },
            Err(_) => (MOTOR_ARM_LENGTH, ROD_LENGTH, HEAD_Z_OFFSET),
        }
    }

    /// Read XMOS XVF3800 4-mic Direction-of-Arrival (DOA_VALUE_RADIANS, resid=20, cmd=19)
    /// directly via Linux USBDEVFS_CONTROL ioctl — ZERO libusb/Python dependencies!
    /// Returns `{:ok, {doa_rad, speech_detected}}` or `{:error, reason}`.
    #[rustler::nif(schedule = "DirtyIo")]
    fn reachy_read_xmos_doa() -> Result<(f64, bool), String> {
        read_xmos_doa_impl()
    }

    #[cfg(target_os = "linux")]
    #[repr(C)]
    struct UsbdevfsCtrlTransfer {
        b_request_type: u8,
        b_request: u8,
        w_value: u16,
        w_index: u16,
        w_length: u16,
        timeout: u32,
        data: *mut u8,
    }

    #[cfg(target_os = "linux")]
    fn find_xmos_usb_device() -> Option<String> {
        let entries = std::fs::read_dir("/sys/bus/usb/devices").ok()?;
        for entry in entries.flatten() {
            let p = entry.path();
            let Ok(vid) = std::fs::read_to_string(p.join("idVendor")) else {
                continue;
            };
            let Ok(pid) = std::fs::read_to_string(p.join("idProduct")) else {
                continue;
            };
            let v = vid.trim().to_ascii_lowercase();
            let pr = pid.trim().to_ascii_lowercase();
            let matches = (v == "38fb" && pr == "1001") || (v == "2886" && pr == "001a");
            if matches {
                let Ok(bus_s) = std::fs::read_to_string(p.join("busnum")) else {
                    continue;
                };
                let Ok(dev_s) = std::fs::read_to_string(p.join("devnum")) else {
                    continue;
                };
                let (Ok(bus), Ok(dev)) = (bus_s.trim().parse::<u32>(), dev_s.trim().parse::<u32>()) else {
                    continue;
                };
                return Some(format!("/dev/bus/usb/{bus:03}/{dev:03}"));
            }
        }
        None
    }

    #[cfg(target_os = "linux")]
    fn read_xmos_doa_impl() -> Result<(f64, bool), String> {
        use std::os::unix::io::AsRawFd;

        // Linux _IOWR('U', 0, struct usbdevfs_ctrltransfer) on 64-bit
        const USBDEVFS_CONTROL: std::os::raw::c_ulong = 0xC018_5500;
        const CONTROL_SUCCESS: u8 = 0;
        const SERVICER_COMMAND_RETRY: u8 = 64;

        unsafe extern "C" {
            fn ioctl(fd: std::os::raw::c_int, request: std::os::raw::c_ulong, ...) -> std::os::raw::c_int;
        }

        let dev_path = find_xmos_usb_device().ok_or_else(|| "xmos_not_found".to_string())?;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&dev_path)
            .map_err(|e| format!("open {dev_path}: {e}"))?;

        let mut buf = [0u8; 9];
        for _ in 0..8 {
            let mut ctrl = UsbdevfsCtrlTransfer {
                b_request_type: 0xC0, // CTRL_IN | VENDOR | DEVICE
                b_request: 0,
                w_value: 0x80 | 19,   // DOA_VALUE_RADIANS cmdid=19
                w_index: 20,          // resid=20
                w_length: 9,          // 1 status + 2 * f32
                timeout: 250,
                data: buf.as_mut_ptr(),
            };
            let ret = unsafe { ioctl(file.as_raw_fd(), USBDEVFS_CONTROL, &mut ctrl as *mut UsbdevfsCtrlTransfer) };
            if ret < 0 {
                return Err(format!("usbdevfs_ioctl_error: {}", std::io::Error::last_os_error()));
            }
            if buf[0] == CONTROL_SUCCESS {
                let doa = f32::from_le_bytes([buf[1], buf[2], buf[3], buf[4]]) as f64;
                let speech_f = f32::from_le_bytes([buf[5], buf[6], buf[7], buf[8]]);
                let speech_u = u32::from_le_bytes([buf[5], buf[6], buf[7], buf[8]]);
                let speech = speech_u != 0 && speech_f != 0.0;
                if doa.is_finite() {
                    return Ok((doa, speech));
                }
                return Err("xmos_non_finite_doa".to_string());
            } else if buf[0] == SERVICER_COMMAND_RETRY {
                std::thread::sleep(std::time::Duration::from_millis(8));
                continue;
            } else {
                return Err(format!("xmos_status_{}", buf[0]));
            }
        }
        Err("xmos_retry_exhausted".to_string())
    }

    #[cfg(not(target_os = "linux"))]
    fn read_xmos_doa_impl() -> Result<(f64, bool), String> {
        Err("xmos_linux_only".to_string())
    }

    // Helpers
    fn validate_finite_angles(angles: Vec<f64>) -> Result<Vec<f64>, String> {
        if angles.len() != 6 || !angles.iter().all(|a| a.is_finite()) {
            Err("Unreachable head pose (non-finite Stewart IK angle)".to_string())
        } else {
            Ok(angles)
        }
    }

    fn try_matrix_from_nested(v: &[Vec<f64>]) -> Result<Matrix4<f64>, String> {
        if v.len() != 4 || v.iter().any(|row| row.len() != 4) {
            return Err("Expected 4x4 transform matrix".to_string());
        }

        for row in v {
            if !row.iter().all(|x| x.is_finite()) {
                return Err("Transform matrix contains non-finite values".to_string());
            }
        }

        Ok(Matrix4::new(
            v[0][0], v[0][1], v[0][2], v[0][3], v[1][0], v[1][1], v[1][2], v[1][3], v[2][0],
            v[2][1], v[2][2], v[2][3], v[3][0], v[3][1], v[3][2], v[3][3],
        ))
    }

    fn matrix_to_nested(m: &Matrix4<f64>) -> Vec<Vec<f64>> {
        vec![
            vec![m[(0, 0)], m[(0, 1)], m[(0, 2)], m[(0, 3)]],
            vec![m[(1, 0)], m[(1, 1)], m[(1, 2)], m[(1, 3)]],
            vec![m[(2, 0)], m[(2, 1)], m[(2, 2)], m[(2, 3)]],
            vec![m[(3, 0)], m[(3, 1)], m[(3, 2)], m[(3, 3)]],
        ]
    }

    fn load(_env: Env, _: Term) -> bool {
        true
    }

    rustler::init!("Elixir.Oira.Kinematics.ReachyNif", load = load);
}

// ============================================================================
// Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;

    fn initialize_kinematics() -> Kinematics {
        let data = fs::read_to_string("motors.json").expect("Unable to read file");
        init_from_motors_json(&data).expect("Failed to initialize")
    }

    #[test]
    fn test_inverse_kinematics() {
        let mut kinematics = initialize_kinematics();
        let t_world_platform =
            nalgebra::Matrix4::new_translation(&nalgebra::Vector3::new(0.0, 0.0, HEAD_Z_OFFSET));
        let r = kinematics.inverse_kinematics(t_world_platform, None);
        let expected_res = [
            0.5469084013213722,
            -0.6911929467384811,
            0.6290593106168814,
            -0.6290625053607944,
            0.6911968541984359,
            -0.5469156644896231,
        ];
        assert!(r
            .iter()
            .zip(expected_res.iter())
            .all(|(a, b)| (a - b).abs() < 1e-6));
    }

    #[test]
    fn test_forward_kinematics() {
        let mut kinematics = initialize_kinematics();
        let joints = vec![0.3, 0.0, 0.0, 0.0, 0.0, 0.0];
        let mut t = kinematics.forward_kinematics(joints, None);
        t[(2, 3)] -= HEAD_Z_OFFSET;
        let t_flat = t.as_slice().to_vec();
        let expected_res = [
            [
                0.9500544312762279,
                0.2784767970164817,
                0.14088027234444309,
                0.0,
            ],
            [
                -0.303810126556134,
                0.928527235235177,
                0.21339301869663957,
                0.0,
            ],
            [
                -0.07138616542684614,
                -0.24553583638638127,
                0.9667554853403684,
                0.0,
            ],
            [
                -0.032726798589555045,
                0.01043105987061096,
                -0.04973316892312707,
                1.0,
            ],
        ];
        let expected_flat: Vec<f64> = expected_res
            .iter()
            .flat_map(|row| row.iter())
            .copied()
            .collect();
        assert!(t_flat
            .iter()
            .zip(expected_flat.iter())
            .all(|(a, b)| (a - b).abs() < 1e-6));
    }

    #[test]
    fn test_ik_fk_consistency() {
        let mut kinematics = initialize_kinematics();
        let t_world_platform =
            nalgebra::Matrix4::new_translation(&nalgebra::Vector3::new(0.0, 0.0, HEAD_Z_OFFSET));
        let r = kinematics.inverse_kinematics(t_world_platform, None);
        kinematics.reset_forward_kinematics(t_world_platform);
        let mut t = kinematics.forward_kinematics(r.clone(), None);
        for _ in 0..100 {
            t = kinematics.forward_kinematics(r.clone(), None);
        }
        let t_flat = t.as_slice().to_vec();
        let expected_res = t_world_platform.as_slice().to_vec();
        assert!(t_flat
            .iter()
            .zip(expected_res.iter())
            .all(|(a, b)| (a - b).abs() < 1e-6));
    }

    #[test]
    fn test_ik_fk_consistency_body_yaw() {
        let body_yaw = 0.1;
        let mut kinematics = initialize_kinematics();
        let t_world_platform =
            nalgebra::Matrix4::new_translation(&nalgebra::Vector3::new(0.0, 0.0, HEAD_Z_OFFSET));
        let r = kinematics.inverse_kinematics(t_world_platform, Some(body_yaw));
        kinematics.reset_forward_kinematics(t_world_platform);
        let mut t = kinematics.forward_kinematics(r.clone(), Some(body_yaw));
        for _ in 0..100 {
            t = kinematics.forward_kinematics(r.clone(), Some(body_yaw));
        }
        let t_flat = t.as_slice().to_vec();
        let expected_res = t_world_platform.as_slice().to_vec();
        assert!(t_flat
            .iter()
            .zip(expected_res.iter())
            .all(|(a, b)| (a - b).abs() < 1e-4));
    }
}


#[cfg(test)]
#[test]
fn rejects_incomplete_geometry_before_installation() {
    assert!(init_from_motors_json("[]").is_err());
    let short = r#"{"branch_position":[],"T_motor_world":[],"solution":0}"#;
    assert!(init_from_motors_json(&format!("[{}]", [short; 6].join(","))).is_err());
}
