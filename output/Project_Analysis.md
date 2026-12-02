# TechNoWiz — Project Analysis & System Manual Specification

## 1. Project Identity
- **System Title**: TECHNOWIZ: A Mobile-Based Competition Management Application
- **Academic Institution**: Cebu Technological University – Tabuelan Extension Campus (BSIT Capstone Project)
- **Workspace Path**: `C:\Users\User\Desktop\TECHNOWIZ`
- **Firebase Backend Project**: `technowiz-73132`

## 2. Technology Stack
- **Frontend Framework**: Flutter (Dart SDK `^3.10.4`), compiled for Flutter Web PWA (`build/web/`, CanvasKit WebAssembly renderer) and mobile platforms (Android/iOS).
- **Backend & Cloud Services**:
  - **Firebase Authentication**: Email/Password sign-in, Google Sign-In OAuth (`signInWithPopup` on Web, native `google_sign_in` on Android/iOS), password recovery email dispatch, and Web `Persistence.LOCAL` session retention.
  - **Cloud Firestore**: Real-time NoSQL database powering live competition synchronization, user profiles, question bank items, quiz sessions, lobby participants, answer submissions, badges, and report signatures.
  - **Firebase Cloud Storage**: Asset and profile storage.
- **Reporting & Document Generation**: `pdf` and `printing` packages for client-side Official PDF Reports and printable Winner/Participant Certificates with customizable signatory templates.
- **Deployment & Hosting**: Static HTTPS Progressive Web App (PWA) deployed on Vercel with `manifest.json`, service worker, and custom `window.technowizPwa` install bridge (`Install TechNoWiz App`).

## 3. User Roles & Verified Modules
1. **All Roles (Authentication & PWA Shell)**
   - Animated Splash Screen (`2.5s` Firebase initialization + session restoration)
   - Login Screen (Email/Username, masked Password, Remember Me, Forgot Password modal, Google Sign-In, Sign Up link, Install TechNoWiz App PWA trigger)
   - Unified Registration Screen (Role selection: Contestant [Solo / Team with dynamic member roster], Quizmaster, Admin; password validation)
2. **Contestant (`lib/screens/competitor/`)**
   - Competitor Dashboard (Team Roster banner, Arena Standby / Active Quiz join panel)
   - Live Quiz Arena & Waiting Lobby
   - Competitor Leaderboard (Overall & level filters, session dropdown)
   - Competitor Badges (19 unlockable badges across Rankings, Mastery, Milestones, Prestige, and Unlocked filters)
   - Quiz History
   - Contestant Profile & Edit Profile + Logout
3. **Administrator (`lib/screens/admin/`)**
   - Admin Command Center Dashboard (Real-time KPIs: Total Users, Total Questions, Total Quiz Events, Ongoing Quizzes; Recent Quiz Sessions)
   - Manage Users Directory (Summary counters for Solo, Teams, Quiz Masters, Admins; team roster expansion)
   - Question Bank CRUD (4 formats: Multiple Choice, Identification, True/False, Fill in the Blank; search, type filters, Add/Edit/Delete)
   - Manage Quiz Sessions & Create Quiz Configuration (Title, description, date/time, venue, custom difficulty levels, timers, point weights, 6-character Quiz Code generation, clone from previous event)
   - Admin Leaderboard (Overall, level tabs, History)
   - Reports & Analytics (Final Rankings, Score Summaries, Contestant Records Directory, Export Official PDF Report, Print Certificates, Manage Certificate signatories)
4. **Quiz Master (`lib/screens/quizmaster/`)**
   - Quiz Master Command Center Dashboard (Active Hub KPIs, Attendance KPIs, Recent Quizzes, 5-tab bottom navigation)
   - Quiz Sessions Hub (Published/active events ready for launch & History)
   - Manage Participants Console (Active 6-character Quiz Code, Total Joined/Ready counters, participant approval roster, History toggle)
   - Live & Historical Leaderboard (Rank 1 Leader, Top Score, Overall & level filters)
   - Quiz Master Profile Side Panel & Logout

## 4. Cloud Firestore Schema Summary
- `users/{uid}`: `uid`, `name`, `fullName`, `displayName`, `email`, `role` (`Contestant` | `Quizmaster` | `Admin`), `contestantType` (`solo` | `team`), `isTeam`, `teamName`, `teamSize`, `teamMembers`, `score`, `status`, `createdAt`, `lastLogin`.
- `questionBank/{questionId}`: `question`, `type` (`Multiple Choice` | `Identification` | `True/False` | `Fill in the Blank`), `difficulty`, `options`, `correctAnswer`, `acceptedAnswers`, `createdAt`.
- `quizzes/{quizId}`: `title`, `description`, `location`, `quizCode` (6-char alphanumeric), `status` (`Waiting` | `Ongoing` | `Finished`), `isPublished`, `levels` (dynamic difficulty configs with timers & points), `questions`, `createdBy`, `createdAt`.
- `quizzes/{quizId}/participants/{uid}` & `submissions/{subId}`: Live lobby join state, approval/ready status, per-question answers, level scores, tie-breaker points, and total score.
- `report_signatures/{docId}` / certificate settings: Customizable official signatory names and titles for PDF Reports and Certificates.

## 5. Build & Run Instructions
1. Verify Flutter SDK (`flutter doctor`).
2. Install dependencies: `flutter pub get`.
3. Development run: `flutter run -d chrome`.
4. Production web build: `flutter build web --release` (generates `build/web/`).
5. Serve `build/web/` over HTTPS (Vercel or local static server) to test live Firebase integration and PWA installation.

## 6. Manuscript Formatting Rules Applied
- **Paper & Margins**: US Letter (8.5" × 11"), 1.5" Left binding margin, 1.0" Top/Right/Bottom margins.
- **Typography**: Times New Roman 12 pt, double-spaced body prose, real Word Heading 1/2/3 styles.
- **APA 7th Edition Figures**: Sequential numbering (`Figure 1`–`Figure 32`) with bold figure number and italic title **above** each centered scaled image and a one-sentence explanatory `Note.` **below**.
- **Automated Navigation**: Word `TOC` (43 entries) and `List of Figures` (32 entries) fields populated with real page numbers via Microsoft Word 16.0 COM automation prior to `.doc` conversion.

